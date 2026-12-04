--!strict
--!optimize 2

--[=[
	@class Delta

	What changed, on the wire, against what the receiver already has.

	A patch is the state layout with every field wrapped in one more presence bit — see
	[Ir.patch], which derives it. This module is the pair of walks over that shape: one that
	compares two values and writes the difference, and one that reads a difference and folds it
	into a baseline.

	**Why this belongs inside the codec rather than beside it.** `delta-compress` writes a type tag
	per value — nineteen ids covering datatypes and diff operations
	(`_refsrc/delta-compress/src/TypeId.luau:4-22`) — because it has no schema
	and cannot do otherwise (`RESEARCH §1`, M4 phase 1). netweave has one, so a patch of a
	twelve-field struct is *twelve bits saying which moved, then the moved values in schema order*.
	Field identity is a position, not a serialised key. Measured on that schema: three bytes against
	twelve for a resend.

	Internal. `nw.replicate` is the public read of it.
]=]

--[[
	Two walks rather than one codec, and the reason is allocation.

	The obvious shape is `diff(old, new) -> patchTable` followed by an ordinary encode, and a decode
	followed by `apply(baseline, patchTable)`. That builds a table per patch on each side — the
	decode-then-rehash cost `RESEARCH §3.8-S` measures in Blink's and Zap's readers, and that
	`Serdes`'s template clone (ByteNet's trick, the one axis where it beat both) exists to avoid.

	It is also *wrong* on the receive side, not merely wasteful. A patch table cannot express "this
	optional field changed to nil": an absent key and a key set to nil are the same table. Charm
	Sync spends a `__none` sentinel table on exactly that problem (`charm-sync/src/patch.luau:10`)
	because it rides Roblox's default serialisation. Reading the bit and folding it into the
	baseline in the same pass has no intermediate to lose the distinction in.
]]

local Buffer = require("../codec/Buffer")
local Ir = require("../codec/Ir")
local Serdes = require("../codec/Serdes")

type Node = Ir.Node
type Field = Ir.Field
type Scope = Ir.Scope
type Flags = { number }

local band = bit32.band
local bor = bit32.bor

--[[
	A patch whose bits say "these fields did not move" is only readable against a value that has
	them. With no baseline it merges into a value missing whatever the patch did not carry, and that
	value reaches the handler as a `t.struct` with a field absent — the one thing every declaration
	promises cannot happen.

	It is not a hostile case. A client that refuses one change holds a baseline the server has
	already moved past, so the next honest patch is computed against something the reader no longer
	has; the fuzzer produced it in 8 of 4,000 mutated rounds without ever having to aim at it
	(`PLAN-M4` phase 6). The recovery already exists — a refused change desyncs the channel and asks
	for it again — and this is what makes the refusal happen instead of the merge.

	**Since `PLAN-M6` D-18 the test is every bit, not every required field.** The rule above let
	through a patch that happened to move everything the schema requires: against nothing it was
	taken for the whole value, and the listener was handed it with each optional the patch had left
	alone absent or at its *default* — a value the server never held, with nothing said (M6 audit
	REPL-7). It could not be told from a snapshot until D-14 made a change against nothing set every
	presence bit. Now it can, with no bit added: `apply` refuses a change against nothing unless
	every bit `buildWhole` sets is set, so a snapshot is never refused and a patch that is not whole
	is never accepted.

	One shared string rather than a built one: a reason that allocates per packet is the property
	`CLAUDE.md` §9 says the rejection path has to keep, and a flood of short patches is exactly the
	shape that would exercise it.
]]
local NO_BASELINE = "a change patched a subject this endpoint has no baseline for"

local PATCH_CHUNK: { [number]: (offset: number, value: number) -> () } = {
	[1] = Buffer.patchU8,
	[2] = Buffer.patchU16,
	[4] = Buffer.patchU32,
}

local READ_CHUNK: { [number]: () -> number } = {
	[1] = Buffer.readU8,
	[2] = Buffer.readU16,
	[4] = Buffer.readU32,
}

local function sized(count: number): any
	return table.create(count)
end

-- -------------------------------------------------------------------------------------------
-- Equality, guided by the node
-- -------------------------------------------------------------------------------------------

--[[
	Does: builds the equality test for one node of a state schema, recursing into optionals,
	      structs, unions, arrays and maps. The closure it returns takes two values of that node's
	      type, either of which may be nil, and answers whether the differ may treat them as
	      unchanged: an absent optional equals its default, buffers compare by bytes, tables by the
	      schema's own fields.
	Effects: none, at build or in the closure — it reads both values and writes neither.
	On error: the build raises nothing. The closure raises the VM's own error for a value of the
	          wrong shape — a number where the schema says struct, array, map or buffer. That is game
	          data from the store, never wire data: `buildDiffer` is the only caller.
	Requires: `node` is the node under a presence bit of a patch tree (`Ir.patch`), so `inner`,
	          `fields`, `branches`, `lookup`, `element` and `value` are set for the kinds that read
	          them.

	Whether two values of this node's type are the same.

	Reference equality first, at every level. ~~That is how Charm's immutable atoms make their own
	diff cheap; a game that replaces pays a pointer compare.~~ Not through the tick: the baseline it
	compares against is always `Tick.snapshot`'s copy, so the top-level compare never fires there and
	an atom costs what a plain table costs (M4 report finding 59; M4-1). What the pointer compare
	still buys is the merge — a value folded into its base shares every untouched subtree with it,
	and those compare in one step the next time round. Charm's own diff does use it that way
	(`charm-sync/src/patch.luau:60`).
]]
local function sameFor(node: Node): (a: any, b: any) -> boolean
	local kind = node.kind

	if kind == "buffer" then
		--[[ Buffers have no value equality in Luau, so this is the one leaf that has to look at
		     bytes. ]]
		return function(a: any, b: any): boolean
			if a == b then
				return true
			end

			if a == nil or b == nil then
				return false
			end

			local length = buffer.len(a)

			if length ~= buffer.len(b) then
				return false
			end

			return buffer.readstring(a, 0, length) == buffer.readstring(b, 0, length)
		end
	elseif kind == "optional" then
		local sameInner = sameFor(node.inner :: Node)
		local default = node.default

		if default ~= nil then
			--[[ Absent and the default are one value to the reader, so they are one value here: a
			     game that leaves the field out and then sets it to the default has not moved it. ]]
			return function(a: any, b: any): boolean
				if a == nil then
					a = default
				end

				if b == nil then
					b = default
				end

				return a == b
			end
		end

		return function(a: any, b: any): boolean
			if a == nil or b == nil then
				return a == b
			end

			return sameInner(a, b)
		end
	elseif kind == "struct" then
		local fields = node.fields :: { Field }
		local count = #fields
		local names: { string } = sized(count)
		local sames: { (a: any, b: any) -> boolean } = sized(count)

		for index, field in fields do
			names[index] = field.name
			sames[index] = sameFor(field.node)
		end

		return function(a: any, b: any): boolean
			if a == b then
				return true
			end

			if a == nil or b == nil then
				return false
			end

			for index = 1, count do
				local name = names[index]

				if not sames[index](a[name], b[name]) then
					return false
				end
			end

			return true
		end
	elseif kind == "union" then
		local branches = node.branches :: { Field }
		local lookup = node.lookup :: { [string]: number }
		local sames: { (a: any, b: any) -> boolean } = sized(#branches)

		for index, branch in branches do
			sames[index] = sameFor(branch.node)
		end

		return function(a: any, b: any): boolean
			if a == b then
				return true
			end

			--[[ A different branch is a different value whatever is inside it, and comparing across
			     branches would be comparing two shapes that share no fields. ]]
			if a == nil or b == nil or a.tag ~= b.tag then
				return false
			end

			--[[ A tag neither branch names cannot be compared, and "changed" is the safe answer: the
			     writer refuses it a moment later and says which value it was. ]]
			local index = lookup[a.tag]

			if index == nil then
				return false
			end

			return sames[index](a.value, b.value)
		end
	elseif kind == "array" then
		local sameElement = sameFor(node.element :: Node)
		local exact = node.count

		if exact then
			--[[
				An exact length is walked by position and `#` is never asked, because an exact array
				of optionals may have holes and `#` over one is a border the VM chooses, not a length.

				It was asked, here and nowhere else: `Serdes`' writer and `Tick`'s `snapshot` and
				`moved` all walk the declared count. So for `t.array(t.optional(t.u8), 4)` built by
				assignment — `slots[1] = 1; slots[4] = 5`, where `#slots` is 1 — a later
				`slots[4] = 6` was seen by `Tick.moved` and called the same here, one position in.
				Nothing was written, the client kept 5 for as long as the border stayed put, neither
				end said a word, and the tick tried again every frame for every recipient
				(M6 audit REPL-1).

				Where the element is not an optional the position after the last is compared too.
				That is the one thing the old length test was right about: the writer refuses such an
				array at any length but its own (`[netweave] array must hold exactly N, got M`), and a
				value with one element too many has to reach it to be refused. An array of optionals
				has no such position — its writer never measures.
			]]
			local last = if (node.element :: Node).kind == "optional" then exact else exact + 1

			return function(a: any, b: any): boolean
				if a == b then
					return true
				end

				if a == nil or b == nil then
					return false
				end

				for index = 1, last do
					if not sameElement(a[index], b[index]) then
						return false
					end
				end

				return true
			end
		end

		return function(a: any, b: any): boolean
			if a == b then
				return true
			end

			if a == nil or b == nil or #a ~= #b then
				return false
			end

			for index = 1, #a do
				if not sameElement(a[index], b[index]) then
					return false
				end
			end

			return true
		end
	elseif kind == "map" then
		local sameValue = sameFor(node.value :: Node)

		return function(a: any, b: any): boolean
			if a == b then
				return true
			end

			if a == nil or b == nil then
				return false
			end

			for key, value in a do
				if not sameValue(value, b[key]) then
					return false
				end
			end

			--[[ The walk above misses keys present only in `b`, so count both ways. Maps are
			     bounded by their declared `max`, so this terminates in the schema's own bound. ]]
			for key in b do
				if a[key] == nil then
					return false
				end
			end

			return true
		end
	end

	--[[ Every other kind — numbers, strings, booleans, enums, instances and the Roblox datatypes —
	     has value equality that means what it says. ]]
	return function(a: any, b: any): boolean
		return a == b
	end
end

-- -------------------------------------------------------------------------------------------
-- The two walks
-- -------------------------------------------------------------------------------------------

--[[ Writes what differs and answers whether anything did. Flags are set into the accumulator
     rather than the buffer, so an outer bit can be decided after the values under it are written —
     which is what lets a nested struct's bit mean "something inside moved". ]]
type Differ = (old: any, new: any, flags: Flags) -> boolean

--[[ Folds a patch into a baseline. Returns the value and whether it is a new one, so an untouched
     sub-struct is returned by reference instead of being cloned — the result shares everything the
     patch did not touch. ]]
type Merger = (base: any, flags: Flags) -> (any, boolean)

local buildDiffer, buildMerger

--[[
	Does: builds the walk that writes a change for one node of a patch tree. The closure it returns
	      takes the recipient's baseline (`old`), the current value (`new`) and the flag
	      accumulator. For each field that differs by `sameFor` it sets that field's presence bit in
	      the accumulator and writes the new value to the outgoing buffer, in schema order, and it
	      returns whether anything differed. A nested struct's bit is set only when something below
	      it was written. `old` nil compares every field against nil. `path` is the dotted field
	      path down to this node, used only in refusal messages, and nil at the root.
	Effects: the closure appends to the outgoing buffer, and to its Instance sidecar for a field that
	         carries Instances, and sets bits in the `flags` table it is handed. It does not write
	         the flag bytes; `commit` in `Delta.build` does.
	On error: the closure raises on game data the schema refuses: `[netweave] field "<path>" is
	          missing` for a required field that moved to nil, the message of `Serdes`' writer for
	          any other value of that field — naming the path where the writer names one — or the
	          VM's own for a value of the wrong shape. Never wire data — both values come from the
	          tick. Bytes written before the raise stay in the buffer and bits stay in `flags`; the
	          caller rolls back (`Outbound.change`).
	Requires: `node` from `Ir.patch`, with its bits assigned. For the closure: an outgoing buffer
	          loaded with no block open (the writers are `Serdes.nodeCodec`'s, which append past a
	          block instead of filling it; `Batch.writeChange` discards any block first), and `flags`
	          holding one number per chunk of the patch scope, zeroed.
]]
function buildDiffer(node: Node, path: string?): Differ
	if node.kind == "struct" then
		local fields = node.fields :: { Field }
		local count = #fields
		local names: { string } = sized(count)
		local differs: { Differ } = sized(count)

		for index, field in fields do
			names[index] = field.name
			differs[index] = buildDiffer(field.node, if path then `{path}.{field.name}` else field.name)
		end

		return function(old: any, new: any, flags: Flags): boolean
			local changed = false

			for index = 1, count do
				local name = names[index]
				local before = if old == nil then nil else old[name]
				local after = if new == nil then nil else new[name]

				if differs[index](before, after, flags) then
					changed = true
				end
			end

			return changed
		end
	end

	--[[ Everything else in a patch tree is the presence bit `Ir.patch` put there. ]]
	local chunk = node.chunkIndex :: number
	local mask = node.mask :: number
	local inner = node.inner :: Node

	if inner.kind == "struct" then
		--[[ A nested struct, recursed into. The bit says "something below moved"; which fields
		     moved is the bits below it. ]]
		local innerDiffer = buildDiffer(inner, path)

		return function(old: any, new: any, flags: Flags): boolean
			if not innerDiffer(old, new, flags) then
				return false
			end

			flags[chunk] = bor(flags[chunk], mask)
			return true
		end
	end

	local same = sameFor(inner)
	local writeInner = Serdes.nodeCodec(inner, path)
	local required = inner.kind ~= "optional"

	--[[ `buildWhole`'s words for the same mistake, built once. Without them a required field set to
	     nil on a subject a client already held reached the leaf writer and was refused in the VM's
	     words — `attempt to compare number <= nil`, no field and no fix — where the same value on
	     a first send named the field (M6 audit REPL-11). ]]
	local missing = `[netweave] field "{path or "value"}" is missing`

	return function(old: any, new: any, flags: Flags): boolean
		if same(old, new) then
			return false
		end

		if required and new == nil then
			error(missing)
		end

		flags[chunk] = bor(flags[chunk], mask)

		--[[ When `inner` is itself an optional — the field was `t.optional(T)` in the state — this
		     is where removal happens and it costs nothing extra. `Serdes`' optional writer clears
		     its own bit for a nil, so the pair reads as "changed, and it is not there now". ]]
		writeInner(new, flags)
		return true
	end
end

--[[
	The change written against **nothing**, which has to be the whole value and was not.

	It used to be the differ run with `old = nil`, and the differ's question is "did this move". An
	optional that is absent has not moved from nil, so its bit stayed clear, and a clear bit reads as
	*unchanged* — true only for a receiver that holds nothing. The sender cannot know that it does.
	Three ways it holds something, each run through the real tick (`tests/replication_runtime.luau`):

	  * a resync answered late. The server honours a second ask when its window closes, by which time
	    the answer to the first has refilled the client;
	  * a change still in flight when the client gave the channel up, folded into nothing a frame
	    before the answer arrives;
	  * a client past `baselinesPerClient`, which is sent every subject whole on every tick and holds
	    the last one each time. This one needs no resync at all.

	In each, `{ n = 2 }` folded into `{ n = 1, tag = 9 }` left `tag = 9` on the client for as long as
	the server left it absent, with nothing said on either side (`PLAN-M6`, found with the resync
	fix).

	So every bit is set here and nothing is compared. An absent optional is written as *changed, and
	not there now*: the outer bit set, and `Serdes`' optional writer clearing its own. The bits were
	already in the layout and the reader already knew the pair, so this is the same number of bytes,
	the same format and the same protocol hash — a snapshot now says what a patch clearing the field
	always said.

	A nested struct's bit is set whether or not anything under it is present, and for the same
	reason: clear, `extra = {}` folded into a held `extra = { a = 5 }` left `a = 5` there.

	A walk of its own rather than a flag the differ reads, so the differ's per-field path — once per
	moved subject per recipient per frame — does not pay a branch for the one time a recipient
	arrives.
]]
type Whole = (new: any, flags: Flags) -> ()

--[[
	Does: builds the walk that writes a whole value for one node of a patch tree: the change against
	      nothing. The closure it returns takes the current value and the flag accumulator — no
	      baseline, and it compares nothing. It sets every presence bit under the node, present or
	      not, and writes every field to the outgoing buffer in schema order; an absent optional is
	      written as "changed, and not there now". `path` is the dotted field path down to this
	      node, used only in the refusal message, and nil at the root.
	Effects: at build, sets in `every` each presence bit the closure will set — one number per chunk
	         of the patch scope, which the caller zeroed and `apply` then reads. The closure appends
	         to the outgoing buffer and its Instance sidecar, and sets bits in the `flags` table it is
	         handed. It does not write the flag bytes; `commit` does.
	On error: the closure raises `[netweave] field "<path>" is missing` for a required field that is
	          nil, and the message of `Serdes`' writer for any other value the schema refuses. Game
	          data only, never wire data. Bytes written before the raise stay in the buffer; the
	          caller rolls back (`Outbound.change`).
	Requires: as `buildDiffer`: `node` from `Ir.patch` with bits assigned; for the closure, an
	          outgoing buffer loaded with no block open and a zeroed `flags`.
]]
local function buildWhole(node: Node, path: string?, every: Flags): Whole
	if node.kind == "struct" then
		local fields = node.fields :: { Field }
		local count = #fields
		local names: { string } = sized(count)
		local wholes: { Whole } = sized(count)

		for index, field in fields do
			names[index] = field.name
			wholes[index] = buildWhole(field.node, if path then `{path}.{field.name}` else field.name, every)
		end

		return function(new: any, flags: Flags)
			for index = 1, count do
				wholes[index](if new == nil then nil else new[names[index]], flags)
			end
		end
	end

	local chunk = node.chunkIndex :: number
	local mask = node.mask :: number
	local inner = node.inner :: Node

	--[[ The bit this node's closure sets on every call, whatever the value: both closures below set
	     it before they look at `new`. Recorded here, where the writer is built, so that what the
	     reader demands of a change against nothing (`apply`) is this walk's own bits and not a second
	     list of them kept beside it. ]]
	every[chunk] = bor(every[chunk], mask)

	if inner.kind == "struct" then
		local innerWhole = buildWhole(inner, path, every)

		return function(new: any, flags: Flags)
			flags[chunk] = bor(flags[chunk], mask)
			innerWhole(new, flags)
		end
	end

	local writeInner = Serdes.nodeCodec(inner, path)
	local required = inner.kind ~= "optional"

	--[[ Built once, so the refusal below costs nothing until it happens. The path, not the leaf's
	     own name, because a nested struct the game left out arrives here as each of its leaves. ]]
	local missing = `[netweave] field "{path or "value"}" is missing`

	return function(new: any, flags: Flags)
		flags[chunk] = bor(flags[chunk], mask)

		--[[ A required field the game left out reaches the writer as nil and is refused there, at
		     the sender, where the differ's "nil has not moved from nil" sent a value the receiver
		     could only refuse and ask for again. Asked here rather than left to the leaf writer,
		     whose own words for nil were the VM's ("attempt to compare number <= nil"); these are
		     `Serdes`' words for the same refusal on a signal, so a schema says one thing whichever
		     class refused the value. ]]
		if required and new == nil then
			error(missing)
		end

		writeInner(new, flags)
	end
end

--[[
	Does: builds the walk that reads a change for one node of a patch tree and folds it into a
	      baseline. The closure it returns takes the baseline (`base`, nil for none) and the flag
	      accumulator already filled from the packet. It reads from the incoming buffer the value of
	      each field whose bit is set, keeps the baseline's value for each whose bit is clear, and
	      returns the merged value and whether that is a new one. A struct is cloned on its first
	      changed field and returned by reference when none changed, so `base` is never written to
	      and the result shares every untouched subtree with it.
	Effects: the closure moves the read cursor, and the Instance sidecar cursor, past the values it
	         reads, and may set the `Buffer.reject` slot.
	On error: never raises on wire data. A clear bit on a required field or a nested struct that
	          `base` does not hold sets the reject slot to `NO_BASELINE`; a value that is short or out
	          of range sets it through `Serdes`' reader. The closure still returns in both cases and
	          what it returns is to be thrown away: the caller asks `Buffer.rejected()` afterwards, as
	          `apply` does.
	Requires: `node` from `Ir.patch`, with its bits assigned. For the closure: inside a read
	          (`Buffer.beginRead`, the limit at the packet's end), the cursor just past the patch's
	          flag bytes, `flags` holding those bytes, and `base` nil or a value of this schema's
	          shape — in practice one this merger returned earlier. With `base` nil the caller has
	          already found every presence bit set (`apply`, D-18): the closure does not ask, and a
	          clear bit on an optional would read as that optional absent.
]]
function buildMerger(node: Node): Merger
	if node.kind == "struct" then
		local fields = node.fields :: { Field }
		local count = #fields
		local names: { string } = sized(count)
		local mergers: { Merger } = sized(count)

		for index, field in fields do
			names[index] = field.name
			mergers[index] = buildMerger(field.node)
		end

		return function(base: any, flags: Flags): (any, boolean)
			local result: any = nil

			for index = 1, count do
				local name = names[index]
				local value, changed = mergers[index](if base == nil then nil else base[name], flags)

				if changed then
					--[[ Cloned on the first change and not before, so a sub-struct nothing touched
					     comes back by reference. ]]
					result = result or (if base == nil then {} else table.clone(base))
					result[name] = value
				end
			end

			if result == nil then
				--[[
					Nothing below moved.

					Against a baseline that had this struct, that is the struct unchanged and it
					comes back by reference — which is the sharing this module exists for.

					Against **no baseline at all** it is a value whose every field is an absent
					optional, and that value still *exists*. Returning the nil baseline there would
					make it indistinguishable from a subject that was removed, which is the one
					thing the root bit is supposed to separate. Found by testing an arrival of
					`t.struct({ a = t.optional(t.u8), b = t.optional(t.u8) })` with neither set.
				]]
				if base == nil then
					return {}, true
				end

				return base, false
			end

			return result, true
		end
	end

	local chunk = node.chunkIndex :: number
	local mask = node.mask :: number
	local inner = node.inner :: Node

	if inner.kind == "struct" then
		local innerMerger = buildMerger(inner)

		return function(base: any, flags: Flags): (any, boolean)
			if band(flags[chunk], mask) == 0 then
				--[[
					A sub-struct the patch did not touch, and nothing to fall back on: the hole
					`NO_BASELINE` describes, because the struct would be absent from the merged
					value.

					~~Either that is the whole of it — see `buildBlank` — or it is the hole.~~ Between
					`PLAN-M6` D-13 and D-18 a struct whose every field below was optional was built
					blank here instead (`buildBlank`), for the two bytes a writer before D-14 sent for
					`{ n = 1, extra = {} }` — and, at the same price, for a patch written against a
					baseline this endpoint had lost that left such a struct alone, which is the same
					bytes. D-18 chose the other side of that trade: `apply` refuses a change against
					nothing unless every bit is set, so a clear bit is no longer read against no
					baseline at all, the blank builder is gone, and those two bytes cost one ask.

					What still reaches this line is a baseline without a struct the schema requires,
					which nothing here builds.
				]]
				if base == nil then
					Buffer.reject(NO_BASELINE)
				end

				return base, false
			end

			return innerMerger(base, flags)
		end
	end

	local _, readInner = Serdes.nodeCodec(inner)

	--[[ Whether the *state* said this field may be absent. An `optional` that the patch did not
	     touch is legitimately nil ~~against no baseline~~ in a baseline that has it absent; anything
	     else is a hole.

	     ~~And what an absent one reads as, where the state named a value for that~~: against no
	     baseline at all a clear bit on an optional with a default was answered with the default
	     (D-13). That is the value REPL-7 found a listener holding which the server never held, and
	     since D-18 `apply` refuses the change before this is asked. A baseline never has such a field
	     nil — `Serdes`' reader puts the default there when it reads the field absent — so there is
	     nothing left for a default to fill in here. ]]
	local required = inner.kind ~= "optional"

	return function(base: any, flags: Flags): (any, boolean)
		if band(flags[chunk], mask) == 0 then
			if base == nil and required then
				Buffer.reject(NO_BASELINE)
			end

			return base, false
		end

		--[[ `readInner` returns nil for an inner optional whose bit is clear, which is the removal
		     case, and the caller assigns it — dropping the key rather than leaving a sentinel. ]]
		return readInner(flags), true
	end
end

-- -------------------------------------------------------------------------------------------

local Delta = {}

--[=[
	@interface Delta
	@within Delta
	.layout Layout -- the patch layout, derived from the state layout
	.write (old: any, new: any) -> boolean -- writes a patch, or nothing and false
	.apply (base: any) -> (any, string?) -- reads a patch and folds it into `base`, or a reason
]=]
export type Delta = {
	layout: Ir.Layout,
	write: (old: any, new: any) -> boolean,
	--[[ `(nil, nil)` is the subject going away and `(nil, reason)` is a change that could not be
	     read. A caller that treats the two the same drops a subject because a peer sent a short
	     packet, which is the difference between a removal and a lie. ]]
	apply: (base: any) -> (any, string?),
}

--[=[
	@within Delta
	@function build
	@param state Layout -- a state layout, from [Ir.lower]
	@return Delta

	The differ and merger for one schema, built once at declaration.

	```lua
	local delta = Delta.build(Ir.lower(schema))

	Buffer.load(record)
	if delta.write(baseline, current) then
		-- something moved, and the patch is in the outgoing buffer
	end
	```

	:::caution
	`write` returns **false and writes nothing** when the two values are the same. A caller that
	frames the result has to ask before it frames, because a patch of nothing is not an empty patch,
	it is the absence of a packet.
	:::

	:::caution
	`write` **raises** on a value the schema refuses: the message of `Serdes`' writer for the field,
	or `[netweave] field "<path>" is missing` for a required field left nil ~~when `old` is nil~~ —
	against nothing, or moved to nil in a patch. The
	values are the game's, never wire data. It appends to whichever outgoing buffer is loaded, with
	no block open, and a raise leaves the bytes it had written — the caller takes a `Buffer.mark`
	first and rolls back, as `Outbound.change` does.
	:::

	:::caution
	`apply` never raises on wire data. Call it inside a read, with the cursor at the patch's flag
	bytes and the limit at the packet's end. It clears the `Buffer.reject` slot first, moves the read
	cursor, and answers `(nil, reason)` for a patch it could not read, leaving the cursor wherever the
	read stopped. `base` is not written to; the value returned shares what the patch did not touch.

	With `base` nil it accepts a removal and a **whole** change — every presence bit set, which is
	what `write(nil, value)` writes — and nothing else: a patch that left any field alone is
	`(nil, reason)` with only its flag bytes read, whether or not the fields it left are optional
	(`PLAN-M6` D-18). The caller's recovery is to ask the sender for the value again.

	`write` and `apply` share one flag accumulator per built `Delta`, so neither is re-entrant.
	:::
]=]
function Delta.build(state: Ir.Layout): Delta
	local layout = Ir.patch(state)
	local root = layout.root

	--[[ The root is the existence bit `Ir.patch` put on, and this reads it directly rather than
	     through `buildDiffer`'s optional case, because the two branches under it are not "changed
	     or not" — they are *gone* and *here is what moved*, and only one of them has a body. ]]
	local rootChunk = root.chunkIndex :: number
	local rootMask = root.mask :: number
	local inner = root.inner :: Node

	--[[ There is always a scope now: the root's own bit guarantees at least one, so the schema with
	     no fields that used to need a degenerate branch has one too. ]]
	local scope = layout.scope :: Scope
	local chunks = scope.chunks
	local count = #chunks
	local bytes = scope.bytes
	local accumulator: Flags = table.create(count, 0)

	--[[
		Every bit a change against nothing has set, per chunk: the test `apply` puts to a change that
		arrives with no baseline under it (`PLAN-M6` D-18).

		Filled by `buildWhole` as it builds the writer of exactly that change, so the two cannot
		disagree: a bit is in here because that walk sets it unconditionally. They are the "did it
		change" bits `Ir.patch` wrapped every field in — a nested struct's and each field's under it,
		an array's, a map's and a union's one each — and none of the bits a *value* owns: an
		optional's "is it there now", a boolean, an enum or union tag, an exact array's per-position
		flags. Those say what the value is and are clear in honest snapshots all the time. The root's
		own bit is not in it either; `apply` has already read that one as "still there".
	]]
	local every: Flags = table.create(count, 0)

	local differ = buildDiffer(inner)
	local merger = buildMerger(inner)
	local whole = buildWhole(inner, nil, every)

	local patches: { (offset: number, value: number) -> () } = sized(count)
	local offsets: { number } = sized(count)
	local reads: { () -> number } = sized(count)

	for index, chunk in chunks do
		patches[index] = PATCH_CHUNK[chunk.width]
		offsets[index] = chunk.offset
		reads[index] = READ_CHUNK[chunk.width]
	end

	--[[ Where the current call's flag bytes start. An upvalue rather than a local of `write`, so that
	     `commit` below is built once here and not once per call: Luau caches a closure only when
	     everything it captures is an upvalue or a module local, and `write` runs once per subject
	     per recipient per frame, where a closure cost 112 B a call for nothing to hold
	     (SECURITY-REPORT-M4 73; `bench/residue` rung 73). ]]
	local flagsAt = 0

	--[[
		Does: writes the accumulated flag chunks into the bytes `write` reserved for them, and
		      answers true so that `write` can return the call.
		Effects: patches the outgoing buffer at `flagsAt` plus each chunk's offset. Moves no cursor.
		On error: none.
		Requires: called from `write`, in the same call that set the `flagsAt` upvalue from
		          `Buffer.reserve` and filled `accumulator`, with the same outgoing buffer still
		          loaded.
	]]
	local function commit(): boolean
		for index = 1, count do
			patches[index](flagsAt + offsets[index], accumulator[index])
		end

		return true
	end

	return {
		layout = layout,

		write = function(old: any, new: any): boolean
			--[[ Marked before the flag bytes are reserved, because "nothing changed" has to leave
			     the buffer exactly as it found it — the caller has not decided to send anything
			     yet. `rollback` is the same rewind the send path uses for an encode that raised. ]]
			local used, instances = Buffer.mark()
			flagsAt = Buffer.reserve(bytes)

			for index = 1, count do
				accumulator[index] = 0
			end

			if new == nil then
				--[[ Gone. The root bit stays clear and there is no body at all, so a removal is the
				     flag bytes and the subject that framed them — usually two. Telling a client
				     nothing is gone would be the same packet, so that case has to be caught here
				     rather than written. ]]
				if old == nil then
					Buffer.rollback(used, instances)
					return false
				end

				return commit()
			end

			if old == nil then
				--[[ A subject this recipient is not known to hold: every field, compared against
				     nothing, so that it is the whole value whatever the recipient does hold. It is
				     always sent — a struct of optionals that are all absent still has to *arrive*,
				     or the client never learns the subject exists. ]]
				whole(new, accumulator)
			elseif not differ(old, new, accumulator) then
				Buffer.rollback(used, instances)
				return false
			end

			accumulator[rootChunk] = bor(accumulator[rootChunk], rootMask)
			return commit()
		end,

		apply = function(base: any): (any, string?)
			--[[ Cleared and then checked, the same two things `Serdes`' reader does and for the same
			     reason. Neither was here until M4 phase 6 went looking: a change whose flag bits
			     claim fields the packet does not carry read **past its own end**, and the values
			     came back as whatever the next packet's bytes happened to be — silently, because
			     nothing asked. G5 says one malformed packet must not stop the rest, and a rejection
			     carried forward from the packet before would do exactly that. ]]
			Buffer.clearRejection()

			for index = 1, count do
				accumulator[index] = reads[index]()
			end

			local short = Buffer.rejected()

			if short then
				return nil, short
			end

			--[[ The subject is gone. `nil` with no failure beside it, which is what separates a
			     removal from a change that could not be read. ]]
			if band(accumulator[rootChunk], rootMask) == 0 then
				return nil, nil
			end

			--[[
				**Against nothing, a change is the whole value only with every bit set** (`PLAN-M6`
				D-18).

				A clear bit says "unchanged", and unchanged from nothing is not a value. The merger
				used to answer it field by field — refuse a required one, take an optional as absent
				or at its default — which accepted any patch that happened to move every required
				field: after a client gave a channel up, a patch still in flight was handed to the
				listener as `{ n = 2, mode = 3, extra = { b = 7 } }` while the server held
				`{ n = 2, tag = 9, mode = 5, extra = { a = 4, b = 8 } }`, defaults the server never
				had, with nothing reported, until the resend (M6 audit REPL-7).

				Since D-14 the writer sets every one of these bits whenever it believes the receiver
				holds nothing, so the test costs no bit: a snapshot always passes it, and a patch
				passes only if it carries every field — in which case it *is* the whole value, byte
				for byte. Asked here, before a value is read, so a refused patch costs its flag bytes.

				What it gives up: the bytes a writer before D-14 sent for a value with an absent
				optional or an empty nested struct are refused now, where D-13 took them. That is
				one ask and one resend from a peer running an older build of the same protocol, and
				both ends of a game ship together.
			]]
			if base == nil then
				for index = 1, count do
					local needed = every[index]

					if band(accumulator[index], needed) ~= needed then
						return nil, NO_BASELINE
					end
				end
			end

			local value = merger(base, accumulator)
			local failure = Buffer.rejected()

			if failure then
				return nil, failure
			end

			return value, nil
		end,
	}
end

return Delta
