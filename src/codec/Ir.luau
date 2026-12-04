--!strict
--!optimize 2

--[=[
	@class Ir

	Lowers a schema to a node tree annotated with everything the compiler needs to know *before*
	it sees a value: how many bytes a subtree always takes, which flag bits it owns, and what
	shape its result table has.

	This pass is the reason netweave is not ByteNet with different names. ByteNet builds closures
	straight from the schema, so a closure can never see its siblings — it cannot know that six
	`u8` fields are six contiguous bytes, or that four booleans share one. Lowering first creates
	the window in which those facts exist.

	Internal. Schemas and channels are the public surface.
]=]

--[[
	Three facts, computed once at definition time, each paying for a different competitor's
	weakness:

	  `fixedSize`   a statically sized packet needs no length prefix, so the framing guarantee
	                costs it nothing (`docs/WIRE-FORMAT.md` §2), and one bounds check covers a
	                whole run rather than one per field.
	  `bits`        booleans, optional presence and small enum tags share a bitfield. Blink spends
	                a byte on each unless the author reaches for `set` (`RESEARCH §3.9-AA`).
	  `template`    a pre-sized table for `table.clone`, so decode never rehashes. ByteNet does
	                this and it is the one axis where it beat both code generators in M0
	                (389 B/packet against 641 and 1474).
]]

local Types = require("../types")

type Descriptor = Types.Descriptor
type Encoding = Types.Encoding

local Ir = {}

local MAX_CHUNK_BITS = 32
local CHUNK_WIDTHS = { 4, 2, 1 }

--[[ Keyed by `Encoding` rather than `string`, so `ENCODING_SIZE[node.storage]` is `number?` and a
     ninth encoding added to `Types.Encoding` and not to this table is a diagnostic rather than a
     runtime nil (M4 report finding 47; `CLAUDE.md` §9, the hand-kept list). ]]
local ENCODING_SIZE: { [Encoding]: number } = {
	u8 = 1,
	u16 = 2,
	u32 = 4,
	i8 = 1,
	i16 = 2,
	i32 = 4,
	f32 = 4,
	f64 = 8,
}

--[=[
	@interface Chunk
	@within Ir
	.width number -- 1, 2 or 4 bytes
	.capacity number -- bits this chunk holds
	.offset number -- byte offset within the bitfield

	One integer of a bitfield. A bitfield is a list of these rather than a single value because
	there is no 24-bit write: 17 bits is three bytes as `u16 + u8`, and four bytes as `u32`.
]=]
export type Chunk = {
	width: number,
	capacity: number,
	offset: number,
}

--[=[
	@interface Scope
	@within Ir
	.bits number -- total flags in this scope
	.bytes number -- what those flags cost, `ceil(bits / 8)`
	.chunks { Chunk }

	A bitfield. Opened at the root of a payload and at each element of a dynamic array or map,
	because those are the only places where the number of flags is not known until runtime.

	A struct does **not** open one: its flags fold into the enclosing scope, so twelve booleans
	nested one struct deep still cost twelve bits rather than a fresh byte.
]=]
export type Scope = {
	bits: number,
	bytes: number,
	chunks: { Chunk },
}

--[=[
	@interface Field
	@within Ir
	.name string
	.node Node
]=]
export type Field = {
	name: string,
	node: Node,
}

--[=[
	@interface Node
	@within Ir
	.kind Kind
	.bits number -- flag bits contributed to the enclosing bitfield
	.fixedSize number? -- bytes always consumed, or nil when it depends on the data
	.instances number? -- instances always consumed, or nil when it depends on the data
	.storage Encoding? -- the narrowed encoding a number is actually written at
	.offset number? -- subtracted before writing, added back on read
	.step number? -- the size of one wire level, when the number is quantised
	.whole boolean? -- whether a number must be an integer, asked on both sides
	.utf8 boolean? -- `string`: the bytes must decode as UTF-8
	.pattern string? -- `string`: a Lua pattern the whole value must match
	.min number? -- a value bound for numbers, a length bound for strings, arrays and maps
	.max number? -- the same, and what the decoder rejects against
	.unit boolean?
	.class string?
	.descendantOf Instance? -- `instance`: the container an arrival must be inside, checked on receive
	.lengthStorage Encoding? -- how a variable length is written; nil when the length is fixed
	.lengthOffset number?
	.count number? -- exact length, when the schema fixed one
	.variants { string }?
	.literal (string | boolean | number)? -- `literal`: the one value; nothing on the wire
	.default (string | boolean | number)? -- `optional`: read where the bit is clear, and never written
	.lookup { [string]: number }? -- variant name to wire index
	.inner Node?
	.element Node?
	.elements { Node }? -- one per position, when an exact-length array's element carries flags
	.key Node?
	.value Node?
	.fields { Field }?
	.branches { Field }? -- `union`: one per branch, in wire order
	.template { [string]: boolean }? -- cloned on decode so the result table never rehashes
	.chunkIndex number? -- which bitfield chunk this node's flag lives in
	.mask number? -- its bit within that chunk
	.tagChunks { number }? -- an enum's tag bits may straddle a chunk boundary
	.tagMasks { number }?
	.scope Scope? -- set when this node opens a bitfield of its own
]=]
export type Node = {
	kind: Types.Kind,
	bits: number,
	fixedSize: number?,
	instances: number?,
	storage: Encoding?,
	offset: number?,
	step: number?,
	whole: boolean?,
	utf8: boolean?,
	pattern: string?,
	min: number?,
	max: number?,
	unit: boolean?,
	class: string?,
	descendantOf: Instance?,
	lengthStorage: Encoding?,
	lengthOffset: number?,
	count: number?,
	variants: { string }?,
	literal: (string | boolean | number)?,
	default: (string | boolean | number)?,
	lookup: { [string]: number }?,
	inner: Node?,
	element: Node?,
	elements: { Node }?,
	key: Node?,
	value: Node?,
	fields: { Field }?,
	branches: { Field }?,
	template: { [string]: boolean }?,
	chunkIndex: number?,
	mask: number?,
	tagChunks: { number }?,
	tagMasks: { number }?,
	scope: Scope?,
}

--[=[
	@interface Layout
	@within Ir
	.root Node
	.scope Scope? -- the payload's own bitfield, if it has any flags
	.fixedSize number? -- total payload bytes, or nil when it varies
	.maxSize number -- the most bytes a payload can ever occupy; always known
	.framing "static" | "counted"

	Everything a channel needs to encode and decode one payload.
]=]
export type Layout = {
	root: Node,
	scope: Scope?,
	fixedSize: number?,
	maxSize: number,
	instances: number?,
	framing: "static" | "counted",
}

--[[ Smallest number of bits that can index `count` distinct values. One variant needs none. ]]
local function bitsToIndex(count: number): number
	local bits = 0
	local capacity = 1

	while capacity < count do
		capacity *= 2
		bits += 1
	end

	return bits
end

--[[
	Smallest unsigned encoding holding `span`. Signed ranges never reach the wire as signed: the
	lower bound is subtracted first, so `i16(-100, 100)` travels as a single unsigned byte.
]]
local function storageFor(span: number): Encoding
	if span <= 255 then
		return "u8"
	elseif span <= 65535 then
		return "u16"
	end

	return "u32"
end

--[[
	`table.create` yields `{unknown}` and Luau arrays are invariant, so pre-sizing a typed array
	needs a cast. Returning `any` keeps the cast in one place: the new solver will not push a
	call site's expected type into a generic return (`spike/inference/README.md`).
]]
local function sized(count: number): any
	return table.create(count)
end

--[[ Any unknown makes the sum unknown. ]]
local function addSize(a: number?, b: number?): number?
	if a == nil or b == nil then
		return nil
	end

	return a + b
end

--[=[
	@within Ir
	@function bitChunks
	@param bits number
	@return { Chunk }

	Splits `bits` flags into the fewest bytes that hold them, `ceil(bits / 8)`, by taking the
	widest chunk that fits the remaining bytes.

	17 bits becomes `u16 + u8`, three bytes. A single `u32` would also be legal and would waste
	one. Zap caps its accumulators at 16 bits and reaches the same total; the cap is not what
	matters, the byte count is (`docs/WIRE-FORMAT.md` §5).
]=]
function Ir.bitChunks(bits: number): { Chunk }
	local chunks: { Chunk } = {}

	if bits <= 0 then
		return chunks
	end

	local remainingBytes = math.ceil(bits / 8)
	local offset = 0
	local assigned = 0

	while remainingBytes > 0 do
		local width = 1

		for _, candidate in CHUNK_WIDTHS do
			if candidate <= remainingBytes then
				width = candidate
				break
			end
		end

		local capacity = math.min(width * 8, MAX_CHUNK_BITS, bits - assigned)

		table.insert(chunks, {
			width = width,
			capacity = capacity,
			offset = offset,
		})

		assigned += capacity
		offset += width
		remainingBytes -= width
	end

	return chunks
end

--[=[
	@within Ir
	@function lengthSize
	@param node Node
	@return number -- bytes the length prefix costs, zero when the length is fixed
]=]
function Ir.lengthSize(node: Node): number
	local storage = node.lengthStorage
	return if storage then ENCODING_SIZE[storage] else 0
end

local function makeScope(bits: number): Scope
	return {
		bits = bits,
		bytes = math.ceil(bits / 8),
		chunks = Ir.bitChunks(bits),
	}
end

local lower: (descriptor: Descriptor) -> Node

--[[
	Does: builds the node for a number descriptor: picks the storage the wire uses (the narrowest
	      unsigned encoding that holds `max - min` for a whole number, the declared `f32` or `f64`
	      for a float, `f64` for a `u53`/`i53` whose span passes four bytes, the narrowest
	      unsigned encoding that holds the count of steps for a quantised one), and records
	      `offset`, `min`, `max`, `step`, `whole` and `fixedSize` beside it. For a quantised number
	      `max` is the top the reader reconstructs, which can sit a rounding above the declared one
	Effects: none; the node is new and shares nothing with the descriptor
	On error: none of its own. A descriptor with no `min` or `max` can fail with the VM's "attempt
	          to perform arithmetic on nil"; one built by `netweave.types` always has both
	Requires: `descriptor.kind == "number"`, built by `netweave.types`: `min` and `max` set, and
	          either `step` (from `t.quantized`) or `encoding`
]]
local function lowerNumber(descriptor: Descriptor): Node
	local min = descriptor.min :: number
	local max = descriptor.max :: number
	local step = (descriptor :: any).step

	--[[
		A quantised number is an integer count of steps, so it lowers to whichever unsigned encoding
		holds the count — which is the whole point: it is the only range on a fractional value that
		narrows the storage, because it says how much precision the author actually needs rather than
		how large the number gets.

		`max` is the reconstructed top rather than the declared one. `t.quantized` already refuses a
		range that is not a whole number of steps, so the two agree to within a rounding of the
		division — and `levels * step + min` is what the *reader* will produce at the top level, so
		comparing it against anything smaller would refuse the schema's own maximum. That is the f32
		bound incident (`Serdes.numberReader`) in a second encoding, avoided by deriving the bound
		from the arithmetic that produces the value rather than from the declaration.
	]]
	if step then
		local levels = math.floor((max - min) / step + 0.5)
		local storage = storageFor(levels)

		return {
			kind = "number",
			bits = 0,
			fixedSize = ENCODING_SIZE[storage],
			instances = 0,
			storage = storage,
			offset = min,
			step = step,
			min = min,
			max = math.max(max, min + levels * step),
			whole = false,
		}
	end

	local encoding = descriptor.encoding :: Encoding

	--[[
		Floats are validated against the range but never re-encoded. Subtracting a lower bound from
		a float and storing it narrower changes which values are representable, which is a
		different promise than the schema made.
	]]
	if encoding == "f32" or encoding == "f64" then
		return {
			kind = "number",
			bits = 0,
			fixedSize = ENCODING_SIZE[encoding],
			instances = 0,
			storage = encoding,
			offset = 0,
			min = min,
			max = max,
			whole = false,
		}
	end

	--[[
		**A whole number wider than four bytes.**

		`u53` and `i53` are the only declared encodings with no storage of their own: a range that
		fits an unsigned 32-bit span narrows exactly like `u32` does, and one that does not is
		carried in an `f64`, where every integer up to 2^53 is exact. That is what makes a `UserId`
		or a millisecond timestamp declarable — until M4 phase 8 the widest integer was `u32` and the
		only thing that reached further was `t.f64`, which is a float and was checked for wholeness
		by the *writer* alone (M4 report).

		`offset` is zero on the wide path and it has to be. `value - min` for `t.i53` spans 2^54, and
		an odd integer above 2^53 is not representable as a double — so subtracting the bound would
		round the very values this exists to carry. It is subtracted only when the span is small
		enough for a narrower storage, where it is exact by construction.
	]]
	local wide = encoding == "u53" or encoding == "i53"
	local span = max - min

	if wide and span > 4294967295 then
		return {
			kind = "number",
			bits = 0,
			fixedSize = ENCODING_SIZE.f64,
			instances = 0,
			storage = "f64",
			offset = 0,
			min = min,
			max = max,
			whole = true,
		}
	end

	local storage = storageFor(span)

	return {
		kind = "number",
		bits = 0,
		fixedSize = ENCODING_SIZE[storage],
		instances = 0,
		storage = storage,
		offset = min,
		min = min,
		max = max,
		whole = true,
	}
end

--[[
	Does: records on `node` how its length travels, from the declared range. `min == max` is an
	      exact length and gets no prefix; anything else gets the narrowest unsigned prefix that
	      holds `max - min`, written as `length - min`
	Effects: writes onto `node`, which the caller passed and keeps: always `min` and `max`, then
	         `count` for an exact length, or `lengthStorage` and `lengthOffset` otherwise
	On error: none
	Requires: `min` and `max` are whole numbers with `0 <= min <= max <= 65535`, which `t.string`,
	          `t.buffer`, `t.array` and `t.map` check at declaration; nothing here does

	Length prefixes narrow the same way values do: `t.array(e, 10, 20)` writes `count - 10` in one
	byte. An exact length has no prefix at all, which is what makes `t.array(entity, 100)` a
	statically sized packet.
]]
local function lowerLength(node: Node, min: number, max: number)
	--[[
		The bounds are carried onto the node, not just consumed here, because the decoder needs
		them: a narrowed prefix admits values the schema forbids. `t.array(e, 0, 200)` writes its
		count in one byte, and a byte holds 255 — so a hostile sender can claim 255 elements
		against a schema that allows 200. The reader rejects that, and it can only do so if the
		limit survived lowering.
	]]
	node.min = min
	node.max = max

	if min == max then
		node.count = min
		return
	end

	node.lengthStorage = storageFor(max - min)
	node.lengthOffset = min
end

--[[
	Does: builds the node for a struct descriptor: lowers each field in `descriptor.order` (sorted
	      names, which is the wire order), and sums the fields' flag bits, fixed sizes and instance
	      counts — a sum is nil as soon as one field's is. Also builds `template`, a table with
	      every field name set to false, for the reader to clone
	Effects: freezes the `template` it built. Nothing of the descriptor is changed
	On error: raises whatever `lower` raises for a field (see `lower`). Declaration time only
	Requires: `descriptor.kind == "struct"`, with `order` and `fields` as `t.struct` leaves them
]]
local function lowerStruct(descriptor: Descriptor): Node
	local order = descriptor.order :: { string }
	local source = descriptor.fields :: { [string]: Descriptor }

	local fields: { Field } = sized(#order)
	local template: { [string]: boolean } = {}

	local bits = 0
	local fixedSize: number? = 0
	local instances: number? = 0

	for index, name in order do
		local child = lower(source[name])

		fields[index] = { name = name, node = child }
		template[name] = false

		bits += child.bits
		fixedSize = addSize(fixedSize, child.fixedSize)
		instances = addSize(instances, child.instances)
	end

	return {
		kind = "struct",
		bits = bits,
		fixedSize = fixedSize,
		instances = instances,
		fields = fields,
		--[[ Frozen so nothing mutates the shared template. `table.clone` of a frozen table returns
		     a mutable copy, which is the intent. ]]
		template = table.freeze(template),
	}
end

--[[
	**A repeated thing that costs nothing is a count, and it has to be refused where it is written.**

	`PLAN-M3` D-4 bounded a claimed length against the bytes remaining, and the comment under that
	bound says "an element cannot be conjured from no bytes". That is the assumption this check
	exists for, because there are elements that can:

	  * `t.enum({ only = true })` — one variant, `bitsToIndex(1)` is zero bits
	  * `t.string(0, 0)` and `t.buffer(0, 0)` — a length of exactly zero, so no prefix and no bytes
	  * a `t.struct` whose every field is one of those

	Measured before this check existed, with two bytes on the wire and no bound in sight:

	  | schema | claimed | result |
	  |---|---|---|
	  | `t.array(t.u8)` | 65,535 | refused, 0.00 ms — the D-4 bound holds |
	  | `t.array(t.enum({ x = true }))` | 65,535 | **accepted**, 65,535 entries, 1.7 ms, +1,024 KB |
	  | `t.array(t.buffer(0, 0))` | 65,535 | **accepted**, 7.3 ms, +2,048 KB |
	  | `t.array(t.struct({ e = t.enum({ x = true }) }))` | 65,535 | **accepted**, 6.8 ms, +6,144 KB |

	**No receive-side rule can fix it**, and that is the whole argument for refusing the declaration.
	For an element that costs nothing the honest packet and the flood are the *same bytes*: a length
	and nothing else. Capping the count by the bytes remaining would cap an honest decode to zero,
	because an honest one has no payload either. The only thing that separates them is a schema
	author saying how many there can be, and a schema that repeats a value carrying no information
	is not saying anything a number would not say better.

	Exact-length arrays are left alone: `t.array(E, 4, 4)` writes no length at all, so there is
	nothing for a peer to claim.

	~~`node.bits == 0 and node.fixedSize == 0 and (node.instances or 0) == 0`~~ **That asked whether
	the node's size is *static* and zero, and the hazard is a size that is *at most* zero** (M6
	audit, CODEC-5, reopening M4 finding 2). `fixedSize` is nil for anything whose size the schema
	does not fix, and three shapes are nil there and can still only ever be empty: a map with a
	maximum of zero, which never gets a `fixedSize`; an exact array of zero elements whose element
	varies in size; and a struct of those and literals. Measured with the old test, two bytes each:

	  | schema | claimed | result |
	  |---|---|---|
	  | `t.array(t.array(t.string, 0))` | 65,535 | **accepted**, 65,535 entries |
	  | `t.array(t.set(t.u16, 0, 0))` | 65,535 | **accepted**, 65,535 entries |
	  | `t.map(t.string(0, 0), t.map(t.u8, t.u8, 0))` | 65,535 | **accepted**, 65,535 tables built for one entry |

	So the question is asked of the most the node can cost: no flag bits, a byte ceiling of zero,
	and no instance it could take. `ceiling` and `mostInstances` are both derived, never nil, and
	both valid on a subtree `lower` has just returned — the only bitfields they count are the nested
	ones, which `lowerArray` and `lowerMap` set as they go, and the node's own is ruled out by the
	`bits` test before either is asked.
]]
local ceiling: (node: Node) -> number
local mostInstances: (node: Node) -> number

--[[
	Does: says whether a value of this node can never put anything on the wire: it needs no flag
	      bit, its byte ceiling is zero and it can take no sidecar entry — whether or not the
	      schema fixes its size
	Effects: none
	On error: none
	Requires: `node` came from `lower`, so the nodes under it that open a bitfield of their own
	          already have their `scope`. The node's own bit positions are not needed
]]
local function carriesNothing(node: Node): boolean
	return node.bits == 0 and ceiling(node) == 0 and mostInstances(node) == 0
end

--[[
	Does: builds the node for an array descriptor. An exact length (`min == max`) unrolls: the
	      array's bits, bytes and instances are the element's times the count, and when the element
	      has flag bits it is lowered once per position into `elements`, because each position
	      needs bit slots of its own. A count of zero has no position, so it gets no `elements`
	      and no bits: `element` is kept, for what the array is an array *of*, and no pass
	      gives it a bit position — `Serdes` builds no codec from it. A variable length has no
	      `fixedSize`, and an element with flag bits is given a bitfield of its own
	      (`element.scope`), one per element on the wire
	Effects: none outside the tree it returns. Inside it, sets `scope` on the element node it has
	         just lowered, for the variable-length case
	On error: raises "t.array was given an element that costs no bytes, no flags and no
	          instances…" for a variable-length array whose element can never cost any
	          (`carriesNothing`), and whatever `lower` raises for the element. Declaration time
	          only; never wire data
	Requires: `descriptor.kind == "array"`, with `element`, `min` and `max` as `t.array` leaves them
]]
local function lowerArray(descriptor: Descriptor): Node
	local elementDescriptor = descriptor.element :: Descriptor
	local element = lower(elementDescriptor)

	if descriptor.min ~= descriptor.max and carriesNothing(element) then
		error(
			`t.array was given an element that costs no bytes, no flags and no instances, so the `
				.. `array carries only its own length — and a peer claiming 65535 of them builds `
				.. `65535 entries out of two bytes, which an honest packet cannot be told apart `
				.. `from. Send the count itself (t.u16), or give the element something to carry: a `
				.. `single-variant t.enum, t.string(0, 0), t.buffer(0, 0), and a list, map or set `
				.. `that can only be empty are all zero bytes on the wire.`
		)
	end

	local node: Node = {
		kind = "array",
		bits = 0,
		element = element,
	}

	lowerLength(node, descriptor.min :: number, descriptor.max :: number)

	local count = node.count

	if count then
		--[[
			An exact length unrolls: the element's flags repeat a known number of times, so they
			fold into the enclosing bitfield rather than costing a byte each. This is how
			`boolean[8]` becomes one byte.
		]]
		node.bits = element.bits * count
		node.fixedSize = if element.fixedSize then element.fixedSize * count else nil
		node.instances = if element.instances then element.instances * count else nil

		if element.bits > 0 and count > 0 then
			--[[
				Each position needs its own bit slots, and a node holds exactly one slot, so the
				element is lowered once per position. Only arrays whose element carries flags pay
				this — `Entity[100]` of plain numbers keeps a single shared node.

				`count > 0`, because a list of positions for an array that has none was one node
				long: `elements[1] = element` ran before anything asked how many there were. The
				array's `bits` were `element.bits * 0`, so no pass numbered that node, and the
				writer and the reader, which trust `#elements`, built one codec from it — a reader
				that raised on every packet, honest ones included, and a writer that refused the
				only legal value, `{}` (M6 audit, CODEC-4). An exact length of zero is no positions,
				which is what `t.array(t.u8, 0)` has always been.
			]]
			local elements: { Node } = sized(count)
			elements[1] = element

			for index = 2, count do
				elements[index] = lower(elementDescriptor)
			end

			node.elements = elements
		end
	else
		--[[
			A count that varies leaves the byte size unknown, but not always the instance count: an
			element that carries no instances carries none however many times it repeats. Saying nil
			here instead would put an always-zero varint in every such packet's frame, which is a byte
			on the wire for information the schema already has (`docs/WIRE-FORMAT.md` §2).
		]]
		node.instances = if element.instances == 0 then 0 else nil

		if element.bits > 0 then
			--[[
				A dynamic array cannot fold its elements' flags into the enclosing scope, because the
				count is not known until runtime. Each element opens a scope of its own, so `boolean[]`
				costs a byte per element. Zap has the same limitation; carrying flags across elements
				is possible and deferred (`RESEARCH §3.8-P`).
			]]
			element.scope = makeScope(element.bits)
		end
	end

	return node
end

--[[
	**How many entries a key can tell apart, where the schema can count them.**

	A map holds one entry per distinct key, so a key with `n` values is a map of at most `n` entries
	whatever its count prefix can express — and until issue #3 nothing here knew it. `ceiling`
	multiplied every map's entry by its `max`, which was always 65535: `t.map(t.boolean, t.u8)`, two
	entries and six bytes at its fullest, derived 131,072, and a third entry — a repeated key, the
	only kind a third can be — was decoded and folded into the first two.

	Three kinds are counted, and they are the three where the count cannot refuse an honest table:

	  * `boolean` — two.
	  * `enum` — one per variant.
	  * a whole number — `max - min + 1`. The key's own writer refuses a value outside the range and
	    a fraction inside it, so a table with more entries than this could not have been written.

	Everything else answers infinity and leaves the bound to the count. A float range is a claim
	about magnitude, not a number of values. A string's space is 256 to the length. A **quantised**
	number is left out on purpose although its levels are countable: its writer *rounds*, so two
	distinct keys a game holds can land on one level, and a table of more entries than levels is
	then one the game can honestly build — counting it would turn a silent collision on the far
	side into a raise at the send, which may be the better behaviour and is not this change's to
	make.
]]
local function keySpace(key: Node): number
	local kind = key.kind

	if kind == "boolean" then
		return 2
	elseif kind == "enum" then
		return #(key.variants :: { string })
	elseif kind == "number" and key.whole then
		return (key.max :: number) - (key.min :: number) + 1
	end

	return math.huge
end

--[[
	Does: builds the node for a map descriptor (a set is a map whose value is a literal). Lowers
	      the key and the value, gives each a bitfield of its own when it has flag bits, records
	      the count prefix from the declared range, and then lowers `max` to the number of
	      distinct keys the key type can take when that is fewer (`keySpace`). The prefix keeps
	      the width the declared range gave it
	Effects: none outside the tree it returns. Inside it, sets `scope` on the key node and the
	         value node it has just lowered
	On error: raises "t.map was given a key and a value that together cost no bytes…" when
	          neither can ever carry anything (`carriesNothing`), whatever the count range;
	          "t.map (or t.set) was declared with at least N entries, and its key can only take
	          M different values…" when the declared minimum is past the key's space; and
	          whatever `lower` raises for the key or the value. Declaration time only; never
	          wire data
	Requires: `descriptor.kind == "map"`, with `key`, `value`, `min` and `max` as `t.map` leaves them
]]
local function lowerMap(descriptor: Descriptor): Node
	local key = lower(descriptor.key :: Descriptor)
	local value = lower(descriptor.value :: Descriptor)

	--[[ The same hazard as a dynamic array, over key and value together. ~~A map is always dynamic,
	     so there is no exact-length case to exempt.~~ Since issue #3 a map can declare an exact
	     count, and it is still not exempt: entries that carry nothing say nothing whatever range
	     their count has, and the one thing such a map could mean is a number (M6 audit, CODEC-5). ]]
	if carriesNothing(key) and carriesNothing(value) then
		error(
			`t.map was given a key and a value that together cost no bytes, no flags and no `
				.. `instances, so the map carries only its own length — and a peer claiming 65535 `
				.. `entries builds them out of two bytes. A key that costs nothing can only ever `
				.. `name one entry anyway; give the key something to distinguish entries by, or `
				.. `send the count itself (t.u16) if "how many" is all the map says.`
		)
	end

	if key.bits > 0 then
		key.scope = makeScope(key.bits)
	end

	if value.bits > 0 then
		value.scope = makeScope(value.bits)
	end

	local node: Node = {
		kind = "map",
		bits = 0,
		key = key,
		value = value,

		--[[ Same derivation as a dynamic array: entries that carry no instances carry none however
		     many there are, and saying nil would put an always-zero varint in the frame. ]]
		instances = if key.instances == 0 and value.instances == 0 then 0 else nil,
	}

	lowerLength(node, descriptor.min :: number, descriptor.max :: number)

	--[[
		The declared range decides how the count is **written**; the key decides how many it may
		**say**, when that is fewer.

		Applied after `lowerLength` rather than folded into the range it is given, and that order is
		the wire: `t.map(t.boolean, V)` has always written a two-byte count, and narrowing it to the
		one byte a bound of two needs would change the bytes of a declaration nobody edited
		(`docs/WIRE-FORMAT.md` is frozen). So the prefix stays what the declaration makes it, and
		`max` — which the reader holds a claimed count to, the writer holds a table to, and `ceiling`
		multiplies by — becomes the smaller of the two. An author who wants the narrower count says
		so: `t.map(t.boolean, V, 0, 2)`.
	]]
	local space = keySpace(key)
	local least = node.min :: number

	if space < least then
		local what = if value.kind == "literal" then "t.set" else "t.map"

		error(
			`{what} was declared with at least {least} entries, and its key can only take {space} `
				.. `different values — so it can never hold that many, and every table sent on it `
				.. `would be refused. Lower the count to {space} or less, or key it by a type with `
				.. `more values.`
		)
	end

	if space < (node.max :: number) then
		node.max = space
	end

	return node
end

--[[
	Does: builds the node tree for one descriptor, recursively: one new node per occurrence, each
	      with `bits` (flag bits it needs from the enclosing bitfield), `fixedSize` (bytes it
	      always takes, or nil) and `instances` (sidecar entries it always takes, or nil), plus
	      what its kind needs. This is the first pass only: no node has a bit *position* yet, and
	      no root bitfield exists. `Ir.lower` runs the passes that add them
	Effects: none on module state or on the descriptor. The tree is new, but an enum's or a
	         union's `variants` list and an instance's `descendantOf` are the descriptor's own,
	         shared rather than copied
	On error: raises `[netweave] cannot lower a "<kind>"` for a kind it does not know, and what
	          `lowerArray` and `lowerMap` raise for a container that carries nothing or a count its
	          key cannot reach. All at declaration, on a schema the game wrote; wire data never
	          reaches this function
	Requires: a descriptor built by `netweave.types`. It is not validated again here: a table that
	          only looks like one fails with a VM error from inside this pass
]]
function lower(descriptor: Descriptor): Node
	local kind = descriptor.kind

	if kind == "boolean" then
		return { kind = kind, bits = 1, fixedSize = 0, instances = 0 }
	elseif kind == "number" then
		return lowerNumber(descriptor)
	elseif kind == "string" or kind == "buffer" then
		local node: Node = { kind = kind, bits = 0, instances = 0 }
		lowerLength(node, descriptor.min :: number, descriptor.max :: number)
		node.fixedSize = node.count

		--[[ Carried through rather than derived: what a string is *allowed to say* is not a property
		     of its length, and the codec is where it has to be asked. `buffer` never has them —
		     `t.buffer` is opaque bytes by definition — but the two share this branch and copying nil
		     costs nothing. ]]
		node.utf8 = (descriptor :: any).utf8
		node.pattern = (descriptor :: any).pattern

		return node
	elseif kind == "vector2" or kind == "vector3" then
		--[[
			A vector is its component schema, `axes` times over. Bare that is `f32` and the old fixed
			widths; named, everything a number node knows applies per component — a narrowed range
			takes a smaller storage, a declared minimum is subtracted, a quantisation step divides.

			The component is lowered as a node and carried on `element`, which is what `cloneNode`
			copies, `Protocol.describe` walks and `Serdes` builds a writer from. Nothing about a
			vector needs its own machinery once the component is a node.
		]]
		local axes = if kind == "vector2" then 2 else 3
		local component = descriptor.element

		if component then
			local element = lower(component)

			return {
				kind = kind,
				bits = 0,
				fixedSize = (element.fixedSize :: number) * axes,
				instances = 0,
				unit = descriptor.unit,
				element = element,
			}
		end

		return { kind = kind, bits = 0, fixedSize = 4 * axes, instances = 0, unit = descriptor.unit }
	elseif kind == "color3" then
		return { kind = kind, bits = 0, fixedSize = 3, instances = 0 }
	elseif kind == "cframe" then
		local component = descriptor.element

		if component then
			--[[
				The position as three of the component, like a vector; the rotation as a quaternion
				with its largest component dropped — three `i16` and a two-bit index saying which,
				in the enclosing bitfield where an enum's tag would go. Seven bytes of rotation
				become six and two bits, against the twelve of the axis-angle vector below
				(`PLAN-M5` phase 5; the M4 report's "compact cframe" row).
			]]
			local element = lower(component)

			return {
				kind = kind,
				bits = 2,
				fixedSize = (element.fixedSize :: number) * 3 + 6,
				instances = 0,
				element = element,
			}
		end

		--[[
			Position plus an axis-angle vector. Zap keeps a table of 24 common rotations and spends
			one byte when a CFrame matches one; the componented form above is the compact spelling.
		]]
		return { kind = kind, bits = 0, fixedSize = 24, instances = 0 }
	elseif kind == "instance" then
		return {
			kind = kind,
			bits = 0,
			fixedSize = 0,
			instances = 1,
			class = descriptor.class,
			descendantOf = descriptor.descendantOf,
		}
	elseif kind == "enum" then
		local variants = descriptor.variants :: { string }
		local lookup: { [string]: number } = {}

		for index, name in variants do
			lookup[name] = index
		end

		return {
			kind = kind,
			bits = bitsToIndex(#variants),
			fixedSize = 0,
			instances = 0,
			variants = variants,
			lookup = lookup,
		}
	elseif kind == "literal" then
		--[[ Nothing on the wire: the value is in both peers' declarations, and the signature
		     carries it so the two agree on which. ]]
		return { kind = kind, bits = 0, fixedSize = 0, instances = 0, literal = descriptor.literal }
	elseif kind == "union" then
		--[[
			A tag, and then whichever branch it names.

			**The branches fork the bit budget rather than summing it.** Only one branch is ever
			present, so its flags may occupy the same bits another branch's would — `assignBits`
			numbers every branch from the same base and the node reserves the widest. A union of two
			structs each carrying three flags is `1 + 3` bits, not `1 + 6`. Zap sums, so its variants
			consume separate bits even though only one can be there (`RESEARCH §3.9-Y`,
			`WIRE-FORMAT.md` §5).

			Bytes cannot fork the same way, because a byte offset is a position in a run rather than
			a slot in a bitfield. So `fixedSize` survives only when every branch agrees on it — which
			is a real case (`t.union({ a = t.u16, b = t.i16 })` is two bytes whichever arrives) and
			not the common one.
		]]
		local variants = descriptor.variants :: { string }
		local source = descriptor.branches :: { [string]: Descriptor }

		local lookup: { [string]: number } = {}
		local branches: { Field } = sized(#variants)

		local widest = 0
		local fixedSize: number? = nil
		local instances: number? = nil
		local sameSize = true
		local sameInstances = true

		for index, name in variants do
			local branch = lower(source[name])

			lookup[name] = index
			branches[index] = { name = name, node = branch }

			if branch.bits > widest then
				widest = branch.bits
			end

			if index == 1 then
				fixedSize = branch.fixedSize
				instances = branch.instances
			else
				if fixedSize ~= branch.fixedSize then
					sameSize = false
				end

				if instances ~= branch.instances then
					sameInstances = false
				end
			end
		end

		return {
			kind = kind,
			bits = bitsToIndex(#variants) + widest,
			fixedSize = if sameSize then fixedSize else nil,
			instances = if sameInstances then instances else nil,
			variants = variants,
			lookup = lookup,
			branches = branches,
		}
	elseif kind == "optional" then
		local inner = lower(descriptor.inner :: Descriptor)

		--[[
			Presence is one bit, and the inner value's own flags are reserved whether or not it is
			present. That is what makes `optional(boolean)` cost two bits and no bytes, and
			therefore keeps a struct of them statically sized.
		]]
		return {
			kind = kind,
			bits = 1 + inner.bits,
			fixedSize = if inner.fixedSize == 0 then 0 else nil,
			instances = if inner.instances == 0 then 0 else nil,
			inner = inner,
			default = descriptor.default,
		}
	elseif kind == "array" then
		return lowerArray(descriptor)
	elseif kind == "map" then
		return lowerMap(descriptor)
	elseif kind == "struct" then
		return lowerStruct(descriptor)
	end

	error(`[netweave] cannot lower a "{kind}"`)
end

--[[
	Does: finds bit `index` (counted from zero) of a bitfield: returns the position in
	      `scope.chunks` of the chunk that holds it, and its mask within that chunk
	Effects: none
	On error: raises `[netweave] bit N is outside a M-bit scope` when the bitfield has no such
	          bit. That is a layout bug — a bit count and a bit assignment that disagree — and
	          never wire data: this runs at declaration
	Requires: `0 <= index < scope.bits`

	Locates bit `index` of a scope: which chunk holds it, and its mask within that chunk.
]]
local function locate(scope: Scope, index: number): (number, number)
	local remaining = index

	for chunkIndex, chunk in scope.chunks do
		if remaining < chunk.capacity then
			return chunkIndex, bit32.lshift(1, remaining)
		end

		remaining -= chunk.capacity
	end

	error(`[netweave] bit {index} is outside a {scope.bits}-bit scope`)
end

--[[
	Does: gives every flag under `node` its place in the bitfield `scope`, starting at bit `next`
	      (counted from zero), and returns the first bit it did not use. A boolean and an optional
	      take one bit; an enum, a union's tag and a compact cframe's index take a run of them; a
	      union's branches all start from the same bit and the widest decides where the caller
	      carries on. It does not go into a variable-length array or a map, whose elements have
	      bitfields of their own (`assignNestedScopes`)
	Effects: writes onto the nodes themselves — `chunkIndex` and `mask` on a boolean and an
	         optional, `tagChunks` and `tagMasks` on an enum, a union and a compact cframe —
	         replacing whatever was there
	On error: raises `[netweave] bit N is outside a M-bit scope` through `locate` when `scope` is
	          smaller than the tree needs. A layout bug, at declaration; never wire data
	Requires: `scope` was made for the bits this tree needs from `next` on (`makeScope` of the
	          root's `bits`), and the tree is not shared with another layout, which this would
	          renumber. Every caller skips a node whose `bits` is zero, and nothing here needs
	          them to

	Hands out bit positions within one scope, depth first, in the order the encoder will visit
	them. Assignment is per *occurrence*: the same `entity` schema used in two channels gets two
	independent sets of slots, which is why lowering never shares nodes between parents.
]]
local function assignBits(node: Node, scope: Scope, next: number): number
	local kind = node.kind

	if kind == "boolean" then
		node.chunkIndex, node.mask = locate(scope, next)
		return next + 1
	elseif kind == "enum" or kind == "cframe" then
		--[[ A compact cframe's two index bits live where an enum's tag does. ]]
		local chunks: { number } = sized(node.bits)
		local masks: { number } = sized(node.bits)

		for index = 1, node.bits do
			chunks[index], masks[index] = locate(scope, next)
			next += 1
		end

		node.tagChunks = chunks
		node.tagMasks = masks
		return next
	elseif kind == "union" then
		local variants = node.variants :: { string }
		local tagBits = bitsToIndex(#variants)

		local chunks: { number } = sized(tagBits)
		local masks: { number } = sized(tagBits)

		for index = 1, tagBits do
			chunks[index], masks[index] = locate(scope, next)
			next += 1
		end

		node.tagChunks = chunks
		node.tagMasks = masks

		--[[
			**Every branch numbered from the same slot**, which is the fork `lowerNumber`'s sibling
			above reserved room for. Only one branch is ever present, so branch A's first flag and
			branch B's first flag are the same bit — and the node returns the widest of them so the
			enclosing scope carries on after the longest branch rather than after the last one.

			A branch with no flags is skipped for the same reason a field with none is: `assignBits`
			has nothing to number and would return `base` anyway.
		]]
		local base = next
		local widest = base

		for _, branch in node.branches :: { Field } do
			if branch.node.bits > 0 then
				local after = assignBits(branch.node, scope, base)

				if after > widest then
					widest = after
				end
			end
		end

		return widest
	elseif kind == "optional" then
		node.chunkIndex, node.mask = locate(scope, next)
		next += 1

		local inner = node.inner :: Node
		if inner.bits > 0 then
			next = assignBits(inner, scope, next)
		end

		return next
	elseif kind == "struct" then
		for _, field in node.fields :: { Field } do
			if field.node.bits > 0 then
				next = assignBits(field.node, scope, next)
			end
		end

		return next
	elseif kind == "array" then
		local elements = node.elements

		if elements then
			for _, element in elements do
				next = assignBits(element, scope, next)
			end
		end

		return next
	end

	return next
end

--[[
	Does: walks the whole tree under `node` and, for every node that carries a bitfield of its own
	      — the element of a variable-length array, a map's key, a map's value — numbers the flags
	      under it from bit zero of that bitfield
	Effects: writes bit positions onto nodes, through `assignBits`
	On error: raises through `assignBits` if a nested bitfield is smaller than its subtree needs.
	          A layout bug, at declaration; never wire data
	Requires: the tree came from `lower` or `patchNode`, so that `scope` is already set on the
	          nodes that own a bitfield; this assigns into those and makes none

	Elements of dynamic arrays and maps carry their own bitfield, so their slots are numbered from
	zero inside it rather than continuing the enclosing scope.
]]
local function assignNestedScopes(node: Node)
	local kind = node.kind

	if kind == "array" then
		local element = node.element :: Node

		if element.scope then
			assignBits(element, element.scope :: Scope, 0)
		end

		assignNestedScopes(element)

		if node.elements then
			for _, copy in node.elements :: { Node } do
				assignNestedScopes(copy)
			end
		end
	elseif kind == "map" then
		local key = node.key :: Node
		local value = node.value :: Node

		if key.scope then
			assignBits(key, key.scope :: Scope, 0)
		end

		if value.scope then
			assignBits(value, value.scope :: Scope, 0)
		end

		assignNestedScopes(key)
		assignNestedScopes(value)
	elseif kind == "struct" then
		for _, field in node.fields :: { Field } do
			assignNestedScopes(field.node)
		end
	elseif kind == "union" then
		--[[ A branch does not open a scope of its own — its flags fork into the enclosing one — but
		     a branch may *contain* a dynamic array or a map, and those do. ]]
		for _, branch in node.branches :: { Field } do
			assignNestedScopes(branch.node)
		end
	elseif kind == "optional" then
		assignNestedScopes(node.inner :: Node)
	end
end

--[=[
	@within Ir
	@function ceiling
	@param node Node
	@return number
	@private

	The most bytes this node can ever consume, derived from the schema rather than declared.

	Every netweave type is bounded — a number by its encoding, a string, an array and a map by the
	range their author gave, an unbounded one by the 65535 its length prefix can express, a map
	also by how many values its key can take — so a ceiling always exists and is often tight. `t.struct({ origin = t.vector3, seq = t.u16 })` can
	never be more than fourteen bytes, and a packet claiming more on that channel is refusable
	before a byte of it is decoded, with the game having declared nothing.

	That is the point. `RESEARCH §3.7-F` records that no surveyed library checks a payload size at
	all, and the reason is that they would have to ask the author for the number. Here the schema
	already knows it.
]=]
function ceiling(node: Node): number
	local kind = node.kind

	--[[
		A node that opens a **scope of its own** pays for it here.

		~~Flags live in the enclosing scope's bytes, not here, so `bits` never adds to a node's own
		ceiling. The layout adds the scope once at the top.~~ **True of the root scope and false of
		every other one, and it made the ceiling smaller than the encoder** — corrected in M3 phase 9
		after an external review measured it.

		Three places open a nested scope, all for the same reason: a count that is not known until
		runtime cannot fold its elements' flags into the enclosing bitfield, so each element carries
		its own (`lowerArray`, `lowerMap` above). `t.array(t.boolean, 0, 10)` therefore costs a byte
		per element, and derived **one** byte for ten of them — so `Batch.read` refused an honest
		three-element packet at stage `budget`, against its own sender, on any channel whose element
		type contained a boolean, an enum or an optional.

		A fixed-length array is not affected and is the control: its positions unroll into the
		enclosing scope, so they have no scope of their own to add.

		The root's scope is on the `Layout` rather than on `root`, so adding it here cannot
		double-count it.
	]]
	local flags = if node.scope then (node.scope :: Scope).bytes else 0
	local prefix = if node.lengthStorage then ENCODING_SIZE[node.lengthStorage] else 0
	local max = node.max
	local body: number

	if kind == "array" then
		local element = node.element

		--[[ A fixed-length array with per-position flags lowers one node per position, so the
		     element list is the authority when it exists. ]]
		if node.elements then
			local total = 0

			for _, positioned in node.elements :: { Node } do
				total += ceiling(positioned)
			end

			body = total
		else
			body = prefix + (max :: number) * ceiling(element :: Node)
		end
	elseif kind == "map" then
		local entry = ceiling(node.key :: Node) + ceiling(node.value :: Node)
		body = prefix + (max :: number) * entry
	elseif kind == "struct" then
		local total = 0

		for _, field in node.fields :: { Field } do
			total += ceiling(field.node)
		end

		body = total
	elseif kind == "union" then
		--[[ The widest branch, not their sum. One arrives; the ceiling is the largest one that can.
		     The tag itself is bits in the enclosing scope and is counted there. ]]
		local widest = 0

		for _, branch in node.branches :: { Field } do
			local size = ceiling(branch.node)

			if size > widest then
				widest = size
			end
		end

		body = widest
	elseif kind == "optional" then
		--[[ Presence is a bit in the enclosing scope; the inner value costs its own ceiling only
		     when it is there, and the ceiling is the worst case. ]]
		body = ceiling(node.inner :: Node)
	elseif kind == "string" or kind == "buffer" then
		body = prefix + (max :: number)
	else
		body = node.fixedSize or 0
	end

	return flags + body
end

--[[
	Does: returns the most sidecar entries a value of this node can take, derived from the schema
	      the way `ceiling` derives bytes: one for an instance, a struct's fields summed, the
	      largest of a union's branches, an array's or a map's maximum count times its entry
	Effects: none
	On error: none
	Requires: `node` came from `lower`. A container's `max` is set (`lowerLength`)

	`node.instances` cannot answer this. It is the count a value *always* takes, and nil as soon as
	that depends on the data — which is the case `carriesNothing` needs told apart from zero: a map
	of `t.instance` values with a maximum of zero is nil there and can never take one.
]]
function mostInstances(node: Node): number
	local kind = node.kind

	if kind == "instance" then
		return 1
	elseif kind == "array" then
		if node.elements then
			local total = 0

			for _, positioned in node.elements :: { Node } do
				total += mostInstances(positioned)
			end

			return total
		end

		return (node.max :: number) * mostInstances(node.element :: Node)
	elseif kind == "map" then
		return (node.max :: number) * (mostInstances(node.key :: Node) + mostInstances(node.value :: Node))
	elseif kind == "struct" then
		local total = 0

		for _, field in node.fields :: { Field } do
			total += mostInstances(field.node)
		end

		return total
	elseif kind == "union" then
		local most = 0

		for _, branch in node.branches :: { Field } do
			local count = mostInstances(branch.node)

			if count > most then
				most = count
			end
		end

		return most
	elseif kind == "optional" then
		return mostInstances(node.inner :: Node)
	end

	return 0
end

--[=[
	@within Ir
	@function lower
	@param descriptor Descriptor -- a type from `netweave.types`
	@return Layout

	@error "t.array was given an element that costs no bytes, no flags and no instances" -- a variable-length array whose element can never cost any: a single-variant enum, `t.string(0, 0)`, a list, map or set that can only be empty, a struct of those
	@error "t.map was given a key and a value that together cost no bytes, no flags and no instances" -- a map whose entries can never carry anything, whatever its count range
	@error "was declared with at least N entries, and its key can only take M different values" -- a map or a set whose minimum count its key type cannot reach
	@error "cannot lower a \"kind\"" -- a descriptor whose kind is not one this pass knows

	Lowers a schema and runs the layout passes over it.

	*Lower*, not *compile*: nothing is generated and there is no build step. This walks a schema
	and annotates it, so that the closure builder never has to ask a question at send time that
	could have been answered at definition time.

	```lua
	local layout = Ir.lower(t.array(t.u8, 100))
	layout.framing   --> "static"
	layout.fixedSize --> 100
	```

	:::caution
	The descriptor is taken as `netweave.types` built it and is not checked again. A table that
	only looks like a type does not get one of the messages above: it fails inside this pass with
	the VM's own error, such as `attempt to perform arithmetic (sub) on nil`. `Channel` and `Trust`
	ask `Types.isType` before they call this. Every raise here is at declaration, on a schema the
	game wrote — wire data never reaches it.
	:::
]=]
function Ir.lower(descriptor: Descriptor): Layout
	local root = lower(descriptor)

	local scope: Scope? = nil
	if root.bits > 0 then
		scope = makeScope(root.bits)
		assignBits(root, scope :: Scope, 0)
	end

	assignNestedScopes(root)

	local flagBytes = if scope then scope.bytes else 0
	local fixedSize = addSize(flagBytes, root.fixedSize)

	return {
		root = root,
		scope = scope,
		fixedSize = fixedSize,

		--[[
			The most bytes a payload on this schema can ever occupy. Unlike `fixedSize` it is never
			nil, because every netweave type is bounded — so every channel has a byte ceiling whether
			or not its author thought to ask for one, and an oversized packet is refusable before it
			is decoded (`PLAN-M3` D-5).
		]]
		maxSize = flagBytes + ceiling(root),

		--[[
			How many instances the payload always consumes, or nil when it depends on the data. The
			transport needs it to skip a refused packet: a packet that is discarded must take its
			sidecar entries with it, or every instance after it is read against the wrong field
			(`docs/WIRE-FORMAT.md` §2).
		]]
		instances = root.instances,

		--[[
			A statically sized packet carries no length prefix: the reader already knows where it
			ends, so the framing guarantee is free for it (`docs/WIRE-FORMAT.md` §2).
		]]
		framing = if fixedSize then "static" else "counted",
	}
end

--[[
	Does: returns a deep copy of the tree under `node`, with the four bit positions (`chunkIndex`,
	      `mask`, `tagChunks`, `tagMasks`) left out of every copied node
	Effects: none on `node`. The copy is not fully separate: `template`, `scope`, `variants`,
	         `lookup` and `descendantOf` are the same objects as the original's, which is safe
	         only because nothing writes to them after lowering
	On error: none
	Requires: none. The copy has no bit positions until `assignBits` runs over it

	A node tree is assigned into a scope by `assignBits`, which writes `chunkIndex` and `mask` onto
	the nodes themselves. A derived layout therefore cannot share nodes with the one it derives
	from — assigning the patch would renumber the state's flags underneath it. Everything below the
	kind is copied; the assignment fields are deliberately not, because `Ir.patch` reassigns them.
]]
local function cloneNode(node: Node): Node
	--[[
		Everything the node **is**, and nothing the layout **assigned** to it.

		This was a field-by-field copy, which is `CLAUDE.md` §9's hand-kept list in the one place
		nothing tests it: a property missing here does not fail to compile and does not fail a round
		trip — it produces a *patch* layout that reads a different value than the state layout wrote.
		M4 phase 8 added four properties to `Node` and this copied none of them, so a `t.quantized`
		field inside `nw.replicate` lost its step on the patch side and came back as a raw count.

		`table.clone` inverts the list to the short one that does not grow: the four bit *positions*,
		which are assignments `assignBits` makes over each tree separately and which would be stale
		here. `template` and `scope` come across shared on purpose — both are read-only structure, and
		dropping the scope left an array element with flags and nowhere to put them.
	]]
	local copy: Node = table.clone(node)

	copy.chunkIndex = nil
	copy.mask = nil
	copy.tagChunks = nil
	copy.tagMasks = nil

	if node.inner then
		copy.inner = cloneNode(node.inner :: Node)
	end

	if node.element then
		copy.element = cloneNode(node.element :: Node)
	end

	if node.elements then
		local elements: { Node } = {}

		for index, one in node.elements :: { Node } do
			elements[index] = cloneNode(one)
		end

		copy.elements = elements
	end

	if node.key then
		copy.key = cloneNode(node.key :: Node)
	end

	if node.value then
		copy.value = cloneNode(node.value :: Node)
	end

	if node.fields then
		local fields: { Field } = {}

		for index, field in node.fields :: { Field } do
			fields[index] = { name = field.name, node = cloneNode(field.node) }
		end

		copy.fields = fields
	end

	if node.branches then
		local branches: { Field } = {}

		for index, branch in node.branches :: { Field } do
			branches[index] = { name = branch.name, node = cloneNode(branch.node) }
		end

		copy.branches = branches
	end

	return copy
end

--[[ One presence bit in front of a node, which is exactly what `lower` produces for `t.optional`.
     Built here rather than through the type layer because `t.optional` refuses to wrap an optional
     — correctly, since `T??` is `T?` to a reader — and a patch needs both bits to mean different
     things. See `Ir.patch`. ]]
local function optionalOf(inner: Node): Node
	return {
		kind = "optional" :: Types.Kind,
		bits = 1 + inner.bits,
		fixedSize = if inner.fixedSize == 0 then 0 else nil,
		instances = if inner.instances == 0 then 0 else nil,
		inner = inner,
	}
end

--[[
	Does: builds the patch shape of one state node. Anything that is not a struct becomes an
	      optional around a copy of it (`cloneNode`): one bit for "did it change", then the whole
	      new value. A struct becomes a struct of its fields' patch shapes, itself wrapped in an
	      optional — one bit for "is anything in here changed" — unless `root` is true, in which
	      case the bare struct is returned for `Ir.patch` to wrap with a bit that means something
	      else
	Effects: none on `node`. The new tree shares no node with it; a patched struct does share the
	         state struct's frozen `template`
	On error: none
	Requires: `node` comes from a layout `Ir.lower` made. The result has no bit positions and no
	          root bitfield until `Ir.patch` assigns them
]]
local function patchNode(node: Node, root: boolean): Node
	if node.kind ~= "struct" then
		return optionalOf(cloneNode(node))
	end

	local source = node.fields :: { Field }
	local fields: { Field } = sized(#source)

	local bits = 0
	local fixedSize: number? = 0
	local instances: number? = 0

	for index, field in source do
		local child = patchNode(field.node, false)

		fields[index] = { name = field.name, node = child }
		bits += child.bits
		fixedSize = addSize(fixedSize, child.fixedSize)
		instances = addSize(instances, child.instances)
	end

	local patched: Node = {
		kind = "struct" :: Types.Kind,
		bits = bits,
		fixedSize = fixedSize,
		instances = instances,
		fields = fields,
		template = node.template,
	}

	--[[ A nested struct gets a bit, so "this sub-struct is untouched" costs a bit rather than a
	     walk — and when it is touched, the bits inside say which of its fields moved. The root's
	     own bit is added by `Ir.patch`, because it means something different from all of these. ]]
	return if root then patched else optionalOf(patched)
end

--[=[
	@within Ir
	@function patch
	@param layout Layout -- a state layout, from [Ir.lower]
	@return Layout -- the layout of a *change* to a payload on it

	The layout of a patch: which fields moved, and their new values.

	**Every field gains one bit and nothing else.** A twelve-field struct where one field changed is
	twelve bits and that field's value — field identity is a *position* in the bitfield rather than
	a serialised key, which is the whole reason delta compression belongs inside a schema-driven
	codec rather than beside one. `delta-compress` writes a type tag per value because it has no
	schema and cannot do otherwise (`RESEARCH §1`, M4 phase 1).

	The derivation is one rule applied recursively: **wrap it in an optional**. That is not a trick,
	it is what the two states of a patched field already are —

	  * a non-optional field becomes `optional(T)`: absent is *unchanged*, present is the new value;
	  * a field that was already `optional(T)` becomes `optional(optional(T))`, and the two bits are
	    different questions — the outer is *did it change*, the inner is *is it there now*. Removal
	    needs no sentinel value, which is what Charm Sync spends a `__none` table on because it
	    rides Roblox's default serialisation where `nil` and absent are the same thing.

	Structs recurse; everything else is replaced whole. An array or map patch is the new array or
	map, because a per-element diff needs its own operation vocabulary — `delta-compress` has five
	such tags — and that is a schema the state schema does not describe. Recorded as a limit rather
	than hidden: a state whose changes are mostly inside a large array gets no win from this, and
	`PLAN-M4` acceptance 8 measures the crossover instead of assuming one.

	:::caution
	The result shares no node with `layout`. `assignBits` writes onto nodes, so a shared tree would
	renumber the state's own flags when the patch was assigned.
	:::
]=]
function Ir.patch(layout: Layout): Layout
	--[[
		The root's bit is **is this subject still there**, and it is the reason a patch needs no
		second packet shape beside it.

		A replicated subject has three states for a given client: unchanged, changed, and gone.
		Unchanged is no packet at all. The other two are one packet whose root bit separates them —
		set, and the bits below say what moved; clear, and there is nothing below because the
		subject has left that client's audience or stopped existing (`PLAN-M4` D-4, "one leaving
		needs to be told to forget").

		It is usually free. A patch's flags are a bitfield rounded up to whole bytes, so a
		twelve-field struct goes from twelve bits to thirteen and stays at two; it costs a byte only
		on a schema whose bit count was already an exact multiple of eight.
	]]
	local root = optionalOf(patchNode(layout.root, true))

	local scope: Scope? = nil
	if root.bits > 0 then
		scope = makeScope(root.bits)
		assignBits(root, scope :: Scope, 0)
	end

	assignNestedScopes(root)

	local flagBytes = if scope then scope.bytes else 0
	local fixedSize = addSize(flagBytes, root.fixedSize)

	return {
		root = root,
		scope = scope,
		fixedSize = fixedSize,
		maxSize = flagBytes + ceiling(root),
		instances = root.instances,

		--[[
			**Always `counted`, whatever the sizes say.**

			~~`if fixedSize then "static" else "counted"`~~, copied from `lower` — and wrong here, for
			a reason `lower` has no way to know: the same channel emits a *removal*, which is the flag
			bytes and nothing else, and a change carrying values. Where a refused one ends cannot be
			known from the schema, so the length prefix earns its byte (`docs/WIRE-FORMAT.md` §2,
			`Batch.writeChange`).

			`t.struct({ a = t.boolean, b = t.enum{x,y} })` patched reported `static` at one byte, and
			`Channel.make` hardcoded `"counted"` beside it — so nothing read this and nothing was
			broken, which is exactly how the next reader of `delta.layout.framing` gets an answer the
			wire format contradicts (M4 report finding 42).
		]]
		framing = "counted",
	}
end

return Ir
