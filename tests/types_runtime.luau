--!strict

--[[
	Runtime behaviour of the type descriptors. The type-level half lives in `types_ok.luau` and
	`types_reject.luau`; this checks what the codec will actually read.

		lune run tests/types_runtime

	The codec itself is phase 4. Nothing here encodes anything.
]]

local t = require("../src/types")

--[[
	Deliberately invalid constructions go through this. The type functions run at analysis time, so
	`t.struct({ id = 5 })` is a type error as well as a runtime one, and this file has to analyze
	clean. Going through `any` hides it from the checker while leaving the runtime guard exposed —
	which is the thing being tested here. The type-level half is `types_reject.luau`.
]]
local invalid = t :: any

local failures = 0

local function check(name: string, condition: boolean)
	if not condition then
		failures += 1
		print(`FAIL  {name}`)
	end
end

--[[ Construction errors are programmer error and must throw, unlike anything off the wire. ]]
local function rejects(name: string, body: () -> ())
	local ok = pcall(body)
	check(name, not ok)
end

-- ---------------------------------------------------------------------------------------------
-- Descriptors carry what the codec needs
-- ---------------------------------------------------------------------------------------------

check("u8 kind", t.u8.kind == "number")
check("u8 encoding", t.u8.encoding == "u8")
check("u8 bounds", t.u8.min == 0 and t.u8.max == 255)
check("i16 bounds", t.i16.min == -32768 and t.i16.max == 32767)
check("boolean kind", t.boolean.kind == "boolean")
check("string default length", t.string.min == 0 and t.string.max == 65535)
check("unit vector flagged", t.unitVector3.unit == true and t.vector3.unit == nil)

-- ---------------------------------------------------------------------------------------------
-- Narrowing produces a new descriptor and leaves the original alone
-- ---------------------------------------------------------------------------------------------

local slot = t.u8(0, 2)
check("narrowed min", slot.min == 0)
check("narrowed max", slot.max == 2)
check("narrowed keeps encoding", slot.encoding == "u8")
check("base untouched", t.u8.max == 255)
check("descriptors are frozen", table.isfrozen(slot :: any))

local pitch = t.f32(-90, 90)
check("float range", pitch.min == -90 and pitch.max == 90)

rejects("range above the encoding", function()
	t.u8(0, 300)
end)

rejects("range below the encoding", function()
	t.u8(-1, 10)
end)

rejects("inverted range", function()
	t.u8(10, 0)
end)

-- ---------------------------------------------------------------------------------------------
-- Bounds that count in whole numbers, and floats that reach their encoding (M4 report)
-- ---------------------------------------------------------------------------------------------

--[[
	`t.u8(0.5, 2.5)` type-checked, lowered and encoded, and delivered a different number than was
	sent with no rejection anywhere: the offset became 0.5, the writer's whole-number test passed on
	the value, `buffer.writeu8(1 - 0.5)` truncated, and the reader added 0.5 back. **Sent 1, got
	0.5.** The declaration is what has to refuse it, because everything downstream was behaving
	correctly given the schema it was handed.
]]
rejects("a fractional integer bound", function()
	t.u8(0.5, 2.5)
end)

rejects("one fractional end is enough", function()
	t.i16(-100, 100.5)
end)

--[[ A string's range is a **length**, and half a byte is not one. Same for a buffer. ]]
rejects("a fractional string length", function()
	t.string(0, 8.5)
end)

rejects("a fractional buffer length", function()
	t.buffer(1.5, 8)
end)

--[[ An array's count does not go through `ranged`, so it is checked separately — and `t.array(x,
     1.5)` lowered happily and then refused every length the game could send. ]]
rejects("a fractional array count", function()
	t.array(t.u8, 1.5)
end)

rejects("and a fractional upper bound on one", function()
	t.array(t.u8, 0, 2.5)
end)

--[[ The half that must still work, which is the whole reason this is a per-encoding question rather
     than a blanket rule: a float range is fractional by nature. ]]
local half = t.f32(-0.5, 0.5)
check("a fractional float bound is what f32 is for", half.min == -0.5 and half.max == 0.5)

--[[
	~~`f32` is `-2^24..2^24` and `f64` is `-2^53..2^53`.~~ Those are the spans in which each encoding
	represents every *integer* exactly, and as a value range they refused ordinary numbers: bare
	`t.f32` refused `1e8`, bare `t.f64` refused `1e18`, and `t.f32(0, 1e9)` was refused at
	declaration — with a range the author never wrote in the message.
]]
check("f32 reaches its encoding's largest finite value", (t.f32.max :: number) > 3.4e38)
check("and f64 reaches a double's", (t.f64.max :: number) > 1.7e308)
check("neither admits infinity", (t.f32.max :: number) < math.huge and (t.f64.max :: number) < math.huge)

local scaled = t.f32(0, 1e9)
check("a range past the integer-exact span is a legal declaration", scaled.max == 1e9)

-- ---------------------------------------------------------------------------------------------
-- A float carried as a count of steps
-- ---------------------------------------------------------------------------------------------

--[[
	`t.quantized` is the one range on a fractional value that narrows the storage. `t.f32(-1, 1)`
	costs four bytes because a float is never re-encoded; this says how much precision the author
	actually needs and lets the layout spend what that costs.

	The declaration carries `step` and no `encoding` — the encoding is chosen at lowering from how
	many steps the range holds, which is the only place that knows.
]]
local normal = t.quantized(-1, 1, 2 / 254)
check("a quantised number is still a number", normal.kind == "number")
check("and carries its step", normal.step == 2 / 254)
check("with the bounds as declared", normal.min == -1 and normal.max == 1)
check("and no encoding of its own", normal.encoding == nil)

rejects("a step of zero", function()
	t.quantized(-1, 1, 0)
end)

rejects("a negative step", function()
	t.quantized(-1, 1, -0.1)
end)

rejects("a step wider than the range", function()
	t.quantized(-1, 1, 3)
end)

rejects("an inverted range", function()
	t.quantized(1, -1, 0.1)
end)

rejects("a range with no width at all", function()
	t.quantized(1, 1, 0.1)
end)

--[[ The one that is a judgement rather than a typo: 0..100 in steps of 3 is 33.3 of them, and which
     end moves is the author's call. Refusing beats rounding one of them silently. ]]
rejects("a range that is not a whole number of steps", function()
	t.quantized(0, 100, 3)
end)

--[[ And the arithmetic that produced the caution: `2 / (2 / 254)` is 254.00000000000003, so the
     check has to be relative or the declaration this type exists for would be refused by it. ]]
check("a step that divides to within a rounding is accepted", t.quantized(-1, 1, 2 / 254).step ~= nil)

rejects("more levels than a four-byte count holds", function()
	t.quantized(0, 1, 1e-11)
end)

-- ---------------------------------------------------------------------------------------------
-- Whole numbers wider than four bytes
-- ---------------------------------------------------------------------------------------------

--[[
	Until M4 phase 8 the widest integer was `t.u32`, so a `UserId` had to be declared `t.f64` — a
	float, whose wholeness only the writer refused. These are the two encodings that reach 2^53 and
	are checked on both sides.
]]
check("u53 spans every integer a double holds", t.u53.min == 0 and t.u53.max == 2 ^ 53)
check("i53 is the same with a sign", t.i53.min == -(2 ^ 53) and t.i53.max == 2 ^ 53)
check("and both are numbers", t.u53.kind == "number" and t.i53.kind == "number")

--[[ Narrowing is the ordinary path: a range whose span fits a smaller storage takes it, and the
     declaration is what says how wide the value *can* be rather than how wide it is stored. ]]
local stamp = t.u53(1, 1000)
check("a narrowed u53 keeps its encoding", stamp.encoding == "u53")
check("and its bounds", stamp.min == 1 and stamp.max == 1000)

rejects("a u53 range below zero", function()
	t.u53(-1, 10)
end)

rejects("a u53 range past what a double holds exactly", function()
	t.u53(0, 2 ^ 54)
end)

rejects("a fractional u53 bound", function()
	t.u53(0, 10.5)
end)

-- ---------------------------------------------------------------------------------------------
-- What a string may contain, not only how long it is
-- ---------------------------------------------------------------------------------------------

--[[
	Client strings reach `SetAsync` keys, `Instance.Name` and chat, where invalid UTF-8 or a control
	character surfaces as an error in game code with no packet to point at. A length bound cannot
	say any of that.
]]
local named = t.string(1, 20, { utf8 = true, pattern = "[%w_]+" })
check("a constrained string keeps its bounds", named.min == 1 and named.max == 20)
check("and records the utf8 flag", named.utf8 == true)
check("and the pattern as written", named.pattern == "[%w_]+")

--[[ `false` records nothing: a descriptor carrying its own default is one two peers can spell
     differently and hash differently for no reason. ]]
check("utf8 = false records nothing", t.string(0, 8, { utf8 = false }).utf8 == nil)
check("and no options at all records nothing", t.string(0, 8).pattern == nil)

rejects("an unknown option", function()
	t.string(0, 8, { utf8 = true, patern = "%d+" } :: any)
end)

rejects("options that are not a table", function()
	t.string(0, 8, "utf8" :: any)
end)

rejects("a utf8 flag that is not a boolean", function()
	t.string(0, 8, { utf8 = "yes" } :: any)
end)

rejects("a pattern that is not a string", function()
	t.string(0, 8, { pattern = 5 } :: any)
end)

rejects("an empty pattern", function()
	t.string(0, 8, { pattern = "" })
end)

--[[ netweave anchors the pattern, so one that carries its own anchor would match a literal caret.
     Refused rather than stripped, because stripping is a silent rewrite of what the author wrote. ]]
rejects("a pattern anchored at the front", function()
	t.string(0, 8, { pattern = "^%w+" })
end)

rejects("a pattern anchored at the back", function()
	t.string(0, 8, { pattern = "%w+$" })
end)

rejects("a pattern that is not a pattern", function()
	t.string(0, 8, { pattern = "%" })
end)

--[[
	The malformed constructs a `string.find` against the empty string never reaches: everything
	behind a literal (M4-1). Lua raises on these *during matching* — that is, on a peer's string,
	on the receive path, outside `reject` — so each has to be refused at the declaration.
]]
for _, malformed in { "a%b", "a%f", "a%fx", "a%1", "a[b", "a[^b", "a(", "a)", "a%", "a(%b" } do
	rejects(`a malformed pattern behind a literal: "{malformed}"`, function()
		t.string(0, 8, { pattern = malformed })
	end)
end

--[[ And the well-formed constructs the same scan has to let through, including the two the old
     last-character check got wrong: `%$` is an escaped dollar, and a `$` or `^` in the middle is
     the literal character. ]]
for _, wellFormed in { "%b()", "%f[%w]%w+", "[%]]+", "[]a]+", "[^%]]*", "%d+%$", "a^b", "a$b", "()a", "%%" } do
	local ok = pcall(function()
		t.string(0, 8, { pattern = wellFormed })
	end)
	check(`a well-formed pattern is accepted: "{wellFormed}"`, ok)
end

--[[
	The cost rule. The matcher backtracks over every unbounded item, so k of them over a value of
	up to `max` bytes is about `max^k` steps, and a peer chooses the bytes: `(.*)@(.*)%.(.*)` at
	the default maximum was measured at 34 seconds per packet (M4-1, `spike/pattern/cost`). The
	budget is 2^16 steps on the product, which lets a short field keep its two `.*`.
]]
rejects("two unbounded items at the default maximum", function()
	t.string(0, 65535, { pattern = "(.*)x(.*)y" })
end)

rejects("three unbounded items on a chat-sized field", function()
	t.string(0, 200, { pattern = "(.*)@(.*)%.(.*)" })
end)

rejects("and `-` and `+` are unbounded too", function()
	t.string(0, 257, { pattern = "(.-)%s+" })
end)

rejects("two items one byte over the budget", function()
	t.string(0, 257, { pattern = "(.*)x(.*)y" })
end)

check("two items inside the budget are accepted", (pcall(function()
	t.string(0, 256, { pattern = "(.*)x(.*)y" })
end)))

check("three items on a short field are accepted", (pcall(function()
	t.string(0, 40, { pattern = "(.*)@(.*)%.(.*)" })
end)))

check("one unbounded item is linear, at any length", (pcall(function()
	t.string(0, 65535, { pattern = "[%w_]+" })
end)))

--[[ ~~"and `?` is bounded"~~ — the name this check had, and the premise the M6 audit broke
     (CODEC-3). It still passes, for the reason below rather than that one: six optional items are
     2^6 ways through, whatever the length. ]]
check("six optional items are sixty-four ways, at any length", (pcall(function()
	t.string(0, 65535, { pattern = "a?b?c?d?e?f?" })
end)))

--[[
	An optional item is a choice, and the rule counts it (M6 audit, CODEC-3).

	The matcher tries `x?` with its character and then without, so n of them over a value that
	fails at its last byte are 2^n attempts: twenty-four `%w?` on a 24-byte string was measured at
	0.25 to 0.39 seconds for one packet. The rule above counted `*`, `+` and `-` and nothing else,
	so that pattern had no unbounded items and passed at any maximum — and the refusal for too many
	`*` told its reader to write `[%w]?[%w]?` instead. The product is `max^k * 2^q` now.
]]
local function refusal(body: () -> ()): string
	local ok, message = pcall(body)

	return if ok then "" else tostring(message)
end

local auditors = refusal(function()
	t.string(0, 40, { pattern = string.rep("%w?", 24) })
end)

check("twenty-four optional items are refused at declaration", auditors ~= "")
check("and the refusal says what it counted", string.find(auditors, "2^24", 1, true) ~= nil)
check("and names the fix: the length, and one class", string.find(auditors, 'charset = "%w"', 1, true) ~= nil)

check("sixteen optional items are the budget exactly", (pcall(function()
	t.string(0, 40, { pattern = string.rep("%w?", 16) })
end)))

rejects("and seventeen are over it", function()
	t.string(0, 40, { pattern = string.rep("%w?", 17) })
end)

--[[ Both kinds in one pattern multiply: 256 lengths for the `*`, and two for each `?`. ]]
check("one unbounded item and eight optional ones at 256", (pcall(function()
	t.string(0, 256, { pattern = "%w*" .. string.rep("%w?", 8) })
end)))

rejects("and a ninth optional one", function()
	t.string(0, 256, { pattern = "%w*" .. string.rep("%w?", 9) })
end)

rejects("one unbounded item is no longer free once an optional one follows it", function()
	t.string(0, 65535, { pattern = "%a+%d?" })
end)

check("and half the length pays for it", (pcall(function()
	t.string(0, 32768, { pattern = "%a+%d?" })
end)))

check("the docstring's own example is far inside the budget", (pcall(function()
	t.string(1, 20, { pattern = "%a+%d?" })
end)))

--[[
	`%b` is a scan to the end of the value, made again each time the matcher arrives at it. Behind
	an unbounded item that is once per length the item tried: `.-%b()` over 65,535 open brackets
	was measured at two seconds, under the rule that called one unbounded item linear at any
	length. Found while fixing the above, and the same premise — a construct the count left out.
]]
rejects("a %b behind an unbounded item, at the default maximum", function()
	t.string(0, 65535, { pattern = ".-%b()" })
end)

check("the same pattern on a short field", (pcall(function()
	t.string(0, 256, { pattern = ".-%b()" })
end)))

rejects("and one byte over", function()
	t.string(0, 257, { pattern = ".-%b()" })
end)

check("a %b the matcher reaches once is a single pass", (pcall(function()
	t.string(0, 65535, { pattern = "%b()" })
end)))

check("so is one in front of the unbounded item", (pcall(function()
	t.string(0, 65535, { pattern = "%b()%w*" })
end)))

--[[ Over one byte an unbounded item takes that byte or does not, which is an optional item. It
     counts as one: `1^k` is 1 for any k, and two hundred `a*` on a one-byte field were accepted —
     cheap, and past the 200 levels Luau's matcher recurses before it raises "pattern too
     complex", on the receive path, on a peer's byte. ]]
rejects("seventeen unbounded items over a single byte", function()
	t.string(0, 1, { pattern = string.rep("a*", 17) })
end)

check("sixteen are the budget, as sixteen optional ones are", (pcall(function()
	t.string(0, 1, { pattern = string.rep("a*", 16) })
end)))

--[[
	No refusal recommends a spelling the rule refuses. Every way of going over the budget is asked
	for its message, and the two spellings the message offers are declared at the longest length
	there is. The old message's `[%w]?[%w]?` is looked for by name.
]]
for _, over in
	{
		{ max = 40, pattern = string.rep("%w?", 24) },
		{ max = 65535, pattern = "(.*)x(.*)y" },
		{ max = 256, pattern = "%w*" .. string.rep("%w?", 9) },
		{ max = 65535, pattern = ".-%b()" },
		{ max = 1, pattern = string.rep("a*", 17) },
	}
do
	local message = refusal(function()
		t.string(0, over.max, { pattern = over.pattern })
	end)

	check(`"{over.pattern}" at {over.max} is refused`, message ~= "")
	check("its refusal does not recommend optional items", string.find(message, "]?", 1, true) == nil)
	check("and offers the charset", string.find(message, 'charset = "%w"', 1, true) ~= nil)
	check("and the single repetition", string.find(message, '"%a%d*"', 1, true) ~= nil)
end

check("the charset it offers is accepted at any length", (pcall(function()
	t.string(0, 65535, { charset = "%w" })
end)))

check("and so is the pattern it offers", (pcall(function()
	t.string(0, 65535, { pattern = "%a%d*" })
end)))

--[[ The length the message tells its reader to lower the maximum to is one the rule accepts, and
     one more is not — a number in a refusal that is itself refused sends its reader round twice. ]]
for _, stated in
	{
		{ pattern = "(.*)x(.*)y", length = 256 },
		{ pattern = "(.*)@(.*)%.(.*)", length = 40 },
		{ pattern = "%w*%w*%w*%w*", length = 16 },
		{ pattern = "%a+%d?", length = 32768 },
		{ pattern = "%w*" .. string.rep("%w?", 9), length = 128 },
		{ pattern = ".-%b()", length = 256 },
	}
do
	local message = refusal(function()
		t.string(0, 65535, { pattern = stated.pattern })
	end)

	check(
		`"{stated.pattern}" is told {stated.length}`,
		string.find(message, `Lower the maximum to {stated.length} or fewer`, 1, true) ~= nil
	)
	check("which is accepted", (pcall(function()
		t.string(0, stated.length, { pattern = stated.pattern })
	end)))
	rejects("and one more is not", function()
		t.string(0, stated.length + 1, { pattern = stated.pattern })
	end)
end

--[[
	The set. `charset` is the option that cannot be refused for cost: it is stored as the pattern
	`[set]*`, one class and one repetition, which the rule above admits at any length — and it is
	stored as that pattern so a peer that wrote the pattern by hand agrees with one that wrote the
	set (`PLAN-M5` phase 5).
]]
local word = t.string(1, 65535, { charset = "%w_" })
check("a charset is stored as its pattern", word.pattern == "[%w_]*")
check("and admits any length, being one unbounded item", word.max == 65535)
check("a negated set is a set", t.string(0, 8, { charset = "^%c" }).pattern == "[^%c]*")
check("a range is a set", t.string(0, 8, { charset = "a-z0-9" }).pattern == "[a-z0-9]*")
check(
	"a bracket first in the set is literal, as Lua reads it",
	t.string(0, 8, { charset = "]%w" }).pattern == "[]%w]*"
)
check("and an escaped one anywhere", t.string(0, 8, { charset = "%w%]" }).pattern == "[%w%]]*")

rejects("a charset that is not a string", function()
	t.string(0, 8, { charset = 5 } :: any)
end)

rejects("an empty charset", function()
	t.string(0, 8, { charset = "" })
end)

rejects("a charset beside a pattern", function()
	t.string(0, 8, { charset = "%w", pattern = "%w+" })
end)

--[[ `"%w]"` between brackets scans as the well-formed set `[%w]` and then a literal bracket, so
     the pattern walk alone would accept a set the author did not write. ]]
rejects("a charset that closes its own brackets", function()
	t.string(0, 8, { charset = "%w]" })
end)

rejects("a charset ending in a lone %", function()
	t.string(0, 8, { charset = "%w%" })
end)

--[[ And the third argument nothing else takes. `t.u8(0, 10, { utf8 = true })` used to be accepted
     and ignored, which looks exactly like an option that worked. ]]
rejects("a third argument on a number", function()
	(t.u8 :: any)(0, 10, { utf8 = true })
end)

--[[ The constructors whose comment said they refused an extra argument, and dropped it (M4-1). ]]
rejects("a fourth argument on t.quantized", function()
	(t.quantized :: any)(0, 1, 0.5, "extra")
end)

rejects("a third argument on t.instance", function()
	(t.instance :: any)("Sound", {}, "extra")
end)

rejects("and on a buffer", function()
	(t.buffer :: any)(0, 10, { utf8 = true })
end)

-- ---------------------------------------------------------------------------------------------
-- One of several shapes
-- ---------------------------------------------------------------------------------------------

local action = t.union({ move = t.struct({ x = t.u8 }), attack = t.u16, wait = t.u8 })

--[[ Sorted, because the tag is a **position** and both peers have to number the branches the same
     way — the rule that already covers struct fields, enum variants and channel ids. ]]
check("branch order is sorted", table.concat(action.variants :: { string }, ",") == "attack,move,wait")
check("and the branches are kept", (action.branches :: any).attack.encoding == "u16")

rejects("a branch that is not a netweave type", function()
	invalid.union({ move = 5 })
end)

rejects("an empty union", function()
	invalid.union({})
end)

rejects("branches that are not a table", function()
	invalid.union("move")
end)

--[[
	The caller's table was kept by reference, unfrozen: swapping a branch after the declaration
	changed what a codec built later encoded and what the signature hashed, with no message (M4
	report, finding 17, and again in `t.union` in M4-1). And a number key reached `table.sort` —
	alone it sorted in silently, mixed with a string it died in the VM's `attempt to compare`.
]]
do
	--[[ Through `invalid`, because a table the test mutates afterwards cannot carry the literal
	     type the type function reads. ]]
	local given: { [string]: any } = { move = t.struct({ x = t.u8 }), wait = t.u8 }
	local declared = invalid.union(given)

	given.wait = t.u16
	given.move = nil

	check(
		"swapping a branch after the declaration changes nothing",
		(declared.branches :: any).wait.encoding == "u8"
	)
	check("nor does removing one", (declared.branches :: any).move ~= nil)
	check("because the declaration froze its own copy", table.isfrozen(declared.branches :: any))

	local fields: { [string]: any } = { id = t.u8 }
	local shape = invalid.struct(fields)
	fields.id = t.string

	check("and a struct's fields are the same story", (shape.fields :: any).id.kind == "number")
end

for _, constructor in { "union", "struct", "enum" } do
	local ok, err = pcall(function()
		invalid[constructor]({ [1] = if constructor == "enum" then true else t.u8 })
	end)

	check(`a number key on a {constructor} is refused`, not ok)
	check(
		"with the fix named, not a VM message",
		not ok and string.find(tostring(err), "string key", 1, true) ~= nil
	)
end

rejects("mixed keys on a union do not reach table.sort", function()
	invalid.union({ a = t.u8, [1] = t.u8 })
end)

--[[ A union is a fresh table on decode, so two entries the sender wrote with equal keys arrive as
     two distinct ones — the same reason a struct, an array and a map are refused as map keys. ]]
rejects("a union as a map key", function()
	invalid.map(action, t.u8)
end)

-- ---------------------------------------------------------------------------------------------
-- What a vector's components are carried at
-- ---------------------------------------------------------------------------------------------

--[[
	Bare, a vector is three `f32` and **unbounded** — a position of `1e38` on an `intent` passes
	`parse`, and `t.unitVector3` covers directions only. Naming a component schema is how a position
	says where the map is, and it narrows the storage while it is at it.
]]
local placed = t.vector3(t.i16(-2048, 2048))
check("a component schema is kept", (placed.element :: any).encoding == "i16")
check("and the vector is still a vector3", placed.kind == "vector3")
check("bare stays f32", t.vector3.encoding == "f32" and t.vector3.element == nil)
check("and the unit flag survives a component", t.unitVector3(t.f32).unit == true)

--[[
	A direction's components are fractions in -1..1. An integer component can hold six directions,
	an unsigned one three, a range short of ±1 none along that axis — and `t.unitVector3(t.u8)`
	was accepted and lowered to three bytes, refusing almost every honest direction on the way
	out (M4-1). Both halves of the check, and the one shape that is the whole point of naming a
	component on a direction: a quantised byte per axis.
]]
for _, whole in { t.i16(-2048, 2048), t.u8, t.u53, t.i8 } do
	rejects(`a direction with a whole-number component: {whole.encoding}`, function()
		t.unitVector3(whole)
	end)
end

rejects("a direction with a quantised component that stops short of -1", function()
	t.unitVector3(t.quantized(0, 1, 0.5))
end)

rejects("and a float one that stops short of 1", function()
	t.unitVector3(t.f32(-1, 0.5))
end)

check(
	"a quantised byte per axis is what a direction wants",
	t.unitVector3(t.quantized(-1, 1, 2 / 254)).unit == true
)
check("and a float over exactly -1..1", t.unitVector3(t.f32(-1, 1)).unit == true)
check("while a position keeps any number it likes", t.vector3(t.quantized(0, 1, 0.5)).kind == "vector3")

--[[ A cframe takes a component the same way, for its position; the rotation compacts with it
     (`PLAN-M5` phase 5). ]]
local posed = t.cframe(t.i16(-2048, 2048))
check("a cframe keeps its component", (posed.element :: any).encoding == "i16")
check("and is still a cframe", posed.kind == "cframe")
check("bare has none", t.cframe.element == nil)

rejects("a cframe with a component that is not a number", function()
	(t.cframe :: any)(t.boolean)
end)

rejects("a cframe with two arguments", function()
	(t.cframe :: any)(t.i16, t.i16)
end)

rejects("a component and then something else", function()
	(t.vector3 :: any)(t.f32, "extra")
end)

rejects("a component that is not a netweave type", function()
	(t.vector3 :: any)(5)
end)

rejects("a component that is not a number", function()
	(t.vector3 :: any)(t.string)
end)

rejects("and one that is optional", function()
	(t.vector2 :: any)(t.optional(t.u8))
end)

-- ---------------------------------------------------------------------------------------------
-- Where an instance came from, not only what it is
-- ---------------------------------------------------------------------------------------------

--[[
	A class says *what* a client handed over and nothing about where it got it: the sidecar admits
	anything the sender can reference. `descendantOf` is the container check, and it takes the
	container itself rather than a name — a game declares its schema at startup, when `workspace`
	exists, and resolving a path per packet would be a tree walk on the receive path.

	The accepting half needs a real Instance and lives in `tests/roblox_runtime.luau`; what lune can
	say is what the declaration refuses.
]]
check("t.player is an instance of class Player", t.player.kind == "instance" and t.player.class == "Player")
check("and carries no container by default", t.player.descendantOf == nil)
check("nor does a bare class", t.instance("Sound").descendantOf == nil)

rejects("options that are not a table", function()
	(t.instance :: any)("BasePart", "workspace")
end)

rejects("an unknown option", function()
	(t.instance :: any)("BasePart", { descendentOf = 1 })
end)

--[[ A name is the spelling that reads correctly and does nothing: `"workspace"` is a string, and
     `IsDescendantOf` takes an Instance. ]]
rejects("a container named as a string", function()
	(t.instance :: any)("BasePart", { descendantOf = "workspace" })
end)

rejects("or as anything else that is not an Instance", function()
	(t.instance :: any)("BasePart", { descendantOf = 5 })
end)

-- ---------------------------------------------------------------------------------------------
-- Wire order never comes from table iteration
-- ---------------------------------------------------------------------------------------------

local entity = t.struct({
	id = t.u8,
	x = t.u8,
	animation = t.u8,
})

check("struct order is sorted", table.concat(entity.order :: { string }, ",") == "animation,id,x")
check("struct keeps its fields", (entity.fields :: any).id.kind == "number")

local weapon = t.enum({ secondary = true, primary = true, melee = true })
check(
	"enum variants are sorted",
	table.concat(weapon.variants :: { string }, ",") == "melee,primary,secondary"
)

-- ---------------------------------------------------------------------------------------------
-- Composites
-- ---------------------------------------------------------------------------------------------

local dynamic = t.array(t.u8)
check("dynamic array bounds", dynamic.min == 0 and dynamic.max == 65535)

local exact = t.array(t.u8, 100)
check("exact array bounds", exact.min == 100 and exact.max == 100)

local bounded = t.array(t.u8, 0, 8)
check("bounded array", bounded.min == 0 and bounded.max == 8)

local sound = t.instance("Sound")
check("instance class", sound.class == "Sound")
check("bare instance has no class", t.instance.class == nil)

check("optional wraps", (t.optional(t.u16).inner :: any).encoding == "u16")

rejects("optional of optional", function()
	invalid.optional(invalid.optional(t.u8))
end)

rejects("array of a non-type", function()
	invalid.array(5)
end)

rejects("struct field that is not a type", function()
	invalid.struct({ id = 5 })
end)

rejects("empty struct", function()
	invalid.struct({})
end)

rejects("empty enum", function()
	invalid.enum({})
end)

rejects("enum variant that is not true", function()
	invalid.enum({ primary = false })
end)

rejects("array longer than the length prefix allows", function()
	t.array(t.u8, 0, 70000)
end)

-- ---------------------------------------------------------------------------------------------
-- The three additions of PLAN-M5 phase 5
-- ---------------------------------------------------------------------------------------------

--[[ A literal is the one value, recorded as declared; the wire half is `serdes_runtime`. ]]
check("a string literal records its value", t.literal("v3").literal == "v3")
check("and a boolean one", t.literal(false).literal == false)
check("and a number one", t.literal(7).literal == 7)

rejects("a table literal", function()
	(t.literal :: any)({})
end)

rejects("a NaN literal", function()
	t.literal(0 / 0)
end)

rejects("an infinite literal", function()
	t.literal(math.huge)
end)

--[[ A set is a map whose value is the literal `true`, and that shape is what the codec and the
     protocol see, so it is asserted rather than trusted. ]]
local unlocked = t.set(t.string(1, 8))
check("a set is a map", unlocked.kind == "map")
check("of the element", (unlocked.key :: any).max == 8)
check(
	"to the literal true",
	(unlocked.value :: any).kind == "literal" and (unlocked.value :: any).literal == true
)

--[[ Through `any` since the M6 audit's `M6-37`: `MapPayload` refuses both at analysis now, and
     `tests/matrix_reject.luau` holds that half. ]]
rejects("a set of a kind a map cannot key by", function()
	(t.set :: any)(t.struct({ x = t.u8 }))
end)

rejects("a set of an optional", function()
	(t.set :: any)(t.optional(t.u8))
end)

rejects("a set of a non-type", function()
	(t.set :: any)(5)
end)

--[[ A map and a set take the count range an array takes, and until issue #3 they took none: every
     one of them was 0..65535 entries whatever the game meant, so the ceiling derived for a channel
     holding one was 65535 entries' worth. The range is recorded as declared; what the codec makes
     of it is `ir_runtime` and `serdes_runtime`. ]]
local roster = t.map(t.u16, t.u8, 0, 8)
check("a map records the range it was given", roster.min == 0 and roster.max == 8)
check("one number is an exact count", t.map(t.u16, t.u8, 4).min == 4 and t.map(t.u16, t.u8, 4).max == 4)
check("and no range is everything the count can express", t.map(t.u16, t.u8).max == 65535)

local picked = t.set(t.u16, 1, 3)
check("a set records its range too", picked.min == 1 and picked.max == 3)
check("and is still a map to the literal true", (picked.value :: any).literal == true)
check("an exact set", t.set(t.u16, 2).min == 2 and t.set(t.u16, 2).max == 2)

rejects("a map whose minimum is above its maximum", function()
	t.map(t.u16, t.u8, 9, 3)
end)

rejects("a map with a negative count", function()
	t.map(t.u16, t.u8, -1, 3)
end)

rejects("a map with more entries than its count can express", function()
	t.map(t.u16, t.u8, 0, 70000)
end)

rejects("a map with a fractional count", function()
	t.map(t.u16, t.u8, 0, 2.5)
end)

rejects("a map whose count is not a number", function()
	(t.map :: any)(t.u16, t.u8, "four")
end)

rejects("a set whose minimum is above its maximum", function()
	t.set(t.u16, 9, 3)
end)

rejects("a set with more entries than its count can express", function()
	t.set(t.u16, 0, 70000)
end)

rejects("a set with a fractional count", function()
	t.set(t.u16, 1.5)
end)

--[[ A default is recorded, and checked against the bounds the descriptor carries — at the
     declaration, which is the line that is wrong. ]]
local speed = t.optional(t.u8, 16)
check("a default is recorded", speed.default == 16)
check("and an optional without one records nothing", t.optional(t.u8).default == nil)
check("a string default", t.optional(t.string(0, 8), "anon").default == "anon")
check("an enum default", t.optional(t.enum({ red = true, blue = true }), "red").default == "red")
check("a boolean default", t.optional(t.boolean, false).default == false)
check("a float default", t.optional(t.f32(0, 1), 0.5).default == 0.5)

--[[ Zero and the empty string beside `false`: the three defaults a game is most likely to write and
     the three a test for "was one given" most easily loses. `false` was asked above and these were
     not, so `default == nil or default == 0` recorded nothing for `t.optional(t.u8, 0)` and every
     suite stayed green (issue #14). ]]
check("a default of zero is recorded", t.optional(t.u8, 0).default == 0)
check("and a float default of zero", t.optional(t.f32(-1, 1), 0).default == 0)
check("and an empty string default", t.optional(t.string(0, 8), "").default == "")

rejects("a default outside the range", function()
	t.optional(t.u8, 300)
end)

rejects("a fractional default on an integer", function()
	t.optional(t.u8, 1.5)
end)

rejects("a default of the wrong kind", function()
	(t.optional :: any)(t.u8, "fast")
end)

rejects("a default that is not finite", function()
	t.optional(t.f32, 0 / 0)
end)

rejects("a string default outside the length", function()
	t.optional(t.string(1, 3), "toolong")
end)

rejects("a default that is not a variant", function()
	(t.optional :: any)(t.enum({ red = true }), "blue")
end)

rejects("a default on a struct", function()
	(t.optional :: any)(t.struct({ x = t.u8 }), 1)
end)

rejects("a default on an array", function()
	(t.optional :: any)(t.array(t.u8), 1)
end)

--[[
	A default is a value the field itself accepts (M6 audit, `M6-34`). The length was asked and the
	contents were not, so a field could *read* as a string its own pattern refuses whenever a peer
	left it out. Each refusal is asserted by its message, because every one of these declarations
	was already a call that could raise for another reason, and a `rejects` that passes on the wrong
	raise is the `maxBytes` test of M3 again.
]]
local function refusedDefault(name: string, needle: string, body: () -> ())
	local ok, message = pcall(body)
	check(
		`{name}: refused, saying "{needle}" — {tostring(message)}`,
		not ok and string.find(tostring(message), needle, 1, true) ~= nil
	)
end

refusedDefault("a default its field's pattern refuses", "does not match the field's own pattern", function()
	t.optional(t.string(1, 8, { pattern = "%d+" }), "abc")
end)

refusedDefault("a default its field's charset refuses", "does not match the field's own pattern", function()
	t.optional(t.string(1, 8, { charset = "%l" }), "Abc")
end)

refusedDefault("a default that is not UTF-8 on a utf8 field", "is not valid UTF-8", function()
	t.optional(t.string(0, 8, { utf8 = true }), "\255\254")
end)

refusedDefault("a default between two steps of a quantised field", "is not on the field's step", function()
	t.optional(t.quantized(0, 1, 0.25), 0.3)
end)

check(
	"a default the pattern accepts is recorded",
	t.optional(t.string(1, 8, { pattern = "%d+" }), "123").default == "123"
)
check("and one the charset accepts", t.optional(t.string(1, 8, { charset = "%l" }), "abc").default == "abc")
check(
	"and valid UTF-8 on a utf8 field",
	t.optional(t.string(0, 8, { utf8 = true }), "caf\195\169").default == "caf\195\169"
)
check(
	"and bytes that are not UTF-8 where the field does not ask",
	t.optional(t.string(0, 8), "\255").default == "\255"
)
check("a quantised default on a step", t.optional(t.quantized(0, 1, 0.25), 0.75).default == 0.75)
check("at either end of the range", t.optional(t.quantized(-1, 1, 0.5), -1).default == -1)

--[[ `0.3 / 0.1` is 2.9999999999999996. Refusing it would refuse the declaration the type is for,
     so the step is asked with `t.quantized`'s own tolerance. ]]
check(
	"and one that is on a step to within a rounding",
	t.optional(t.quantized(0, 1, 0.1), 0.3).default == 0.3
)
check("a float field's default is not asked to be exact in f32", t.optional(t.f32, 0.1).default == 0.1)

-- ---------------------------------------------------------------------------------------------
-- A hand-built table is not a schema (M4 report finding 7)
-- ---------------------------------------------------------------------------------------------

--[[
	`isType` was a shape test — a table with a string `kind` — so every invariant the constructors
	enforce was advisory. Measured for five shapes: `order = {"a","a"}` double-encodes, a `max` of
	2^31 gives a 2 GB ceiling the `maxBytes` policy is then measured against, `variants = {}` lowers
	to zero bits, and `nw.validate(bogus, 5)` minted a `Trusted`. It asks a weak set of what this
	module built instead, and a set cannot be entered by copying a field.
]]
local forged: any = { kind = "number", encoding = "u8", min = 0, max = 2 ^ 31 }

check("a hand-built table is not a netweave type", not t.isType(forged))
check("while a real one is", t.isType(t.u8))
check("including a callable used bare", t.isType(t.string) and t.isType(t.vector3) and t.isType(t.instance))
check("and one it produced", t.isType(t.u8(0, 5)) and t.isType(t.instance("Sound")))

--[[ The shape the set exists for: a clone carries every field and is still not one of ours. ]]
check("a clone of a real descriptor is not one", not t.isType(table.clone(t.u8 :: any)))

for name, build in
	{
		optional = function()
			local _ = t.optional(forged)
		end,
		array = function()
			local _ = t.array(forged)
		end,
		["map key"] = function()
			local _ = t.map(forged, t.u8)
		end,
		["map value"] = function()
			local _ = t.map(t.u8, forged)
		end,
		set = function()
			local _ = t.set(forged)
		end,
		--[[ Through `any`, because the analyser refuses these two on its own — `StructPayload` and
		     `UnionPayload` say "not a netweave type" at the call — and this section is about the
		     *runtime* half, which a game reaching them through a table built at runtime gets. ]]
		struct = function()
			local _ = (t.struct :: any)({ n = forged })
		end,
		union = function()
			local _ = (t.union :: any)({ a = forged })
		end,
		--[[ The four callables that take a component were the constructors this section missed:
		     they asked for a table whose `kind` is "number" and nothing more, under a comment
		     saying a forged one was refused. `t.vector3(forged)` came back as a value `t.isType`
		     calls a type (M6 audit, DOC-1). ]]
		vector2 = function()
			local _ = t.vector2(forged)
		end,
		vector3 = function()
			local _ = t.vector3(forged)
		end,
		unitVector3 = function()
			local _ = t.unitVector3({ kind = "number", encoding = "f32", min = -1, max = 1 } :: any)
		end,
		cframe = function()
			local _ = t.cframe(forged)
		end,
	} :: { [string]: () -> () }
do
	rejects(`a forged descriptor inside t.{name}`, build)
end

--[[ Without bounds the same table was accepted and `Ir.lower` then died on it in the VM's words,
     "attempt to perform arithmetic (sub) on nil". And what the constructor says has to be about
     the table, not about its kind: the kind is the one thing that was right. ]]
do
	local ok, message = pcall(function()
		return t.vector3({ kind = "number" } :: any)
	end)

	check("a component with a kind and nothing else is refused where it is written", not ok)
	check(
		"and the refusal says the table is not netweave's",
		string.find(tostring(message), "a table netweave did not build", 1, true) ~= nil
	)
	check("a real component is still a component", t.isType(t.vector3(t.i16(-2048, 2048))))
	check("and so is a bare callable", t.isType(t.vector3(t.f32)))
end

-- ---------------------------------------------------------------------------------------------
-- A bad argument is refused in netweave's words (M6 audit, DOC-5)
-- ---------------------------------------------------------------------------------------------

--[[
	`t.array(t.u8, "x")` reached `lower >= 0` and raised the VM's "attempt to compare number <=
	string", which names neither `t.array` nor what to write instead — where `t.map` and `t.set`
	given the same argument had a sentence for it. Strict mode refuses all of these; a script that
	is not strict reaches the runtime check, which is the half this file tests.
]]
local function refusedSaying(name: string, body: () -> (), needle: string)
	local ok, message = pcall(body)

	check(`{name}: refused`, not ok)
	check(
		`{name}: says "{needle}", not "{tostring(message)}"`,
		string.find(tostring(message), needle, 1, true) ~= nil
	)
end

refusedSaying("an array length that is a string", function()
	invalid.array(t.u8, "x")
end, "array length was given a string, and a length is a number")

refusedSaying("an array maximum that is a string", function()
	invalid.array(t.u8, 0, "x")
end, "array length was given a string, and a length is a number")

refusedSaying("an array length that is a table", function()
	invalid.array(t.u8, {})
end, "array length was given a table")

refusedSaying("the same on an array of optionals, which asks about its length first", function()
	invalid.array(t.optional(t.u8), "x")
end, "array length was given a string")

--[[ The two that already had a sentence, held to it so the three spellings of a count stay three
     spellings of one refusal. ]]
refusedSaying("a map count that is a string", function()
	invalid.map(t.u8, t.u8, "x")
end, "map entry count was given a string, and a count is a number")

refusedSaying("a set count that is a string", function()
	invalid.set(t.u8, "x")
end, "set entry count was given a string, and a count is a number")

check("a length that is a number is still a length", t.array(t.u8, 4).min == 4 and t.array(t.u8, 4).max == 4)

-- ---------------------------------------------------------------------------------------------
-- The matcher's own limits are the declaration's to refuse (M6 audit, CODEC-6)
-- ---------------------------------------------------------------------------------------------

--[[
	Lua's matcher holds 32 captures and raises "too many captures" on opening a 33rd — at match
	time, so on the receive path, on a peer's string. `string.rep("(%d)", 33)` was accepted and
	every string of 33 digits then raised inside the reader (measured: `Serdes:4353: too many
	captures`), and the sender's own writer raised on the same value. The walk counted how deep
	the parentheses nest and never how many there are.
]]
refusedSaying("a pattern with 33 captures", function()
	t.string(0, 120, { pattern = string.rep("(%d)", 33) })
end, "33 captures, and Lua's matcher holds 32")

refusedSaying("33 position captures", function()
	t.string(0, 120, { pattern = string.rep("()", 33) })
end, "33 captures")

refusedSaying("33 captures nested", function()
	t.string(0, 120, { pattern = string.rep("(", 33) .. "a" .. string.rep(")", 33) })
end, "33 captures")

check(
	"32 captures are a pattern",
	t.string(0, 120, { pattern = string.rep("(%d)", 32) }).pattern == string.rep("(%d)", 32)
)

--[[
	The matcher's other limit is depth: it recurses once per capture it opens, once per capture it
	closes and once per quantified item it takes, and raises "pattern too complex" at 200. No rule
	names it, because the two rules above bound it: 32 captures are 64 levels, and the cost rule
	admits sixteen quantified items at most. This is that pattern — the deepest one `t.string`
	accepts — run over a value that takes every item, so a cost budget raised far enough to let
	the depth through fails here rather than on a peer's string. Anchored as `Serdes` anchors it.
]]
do
	local deepest = string.rep("(a)", 16) .. string.rep("(a?)", 16)
	local accepted, schema = pcall(function()
		return t.string(0, 32, { pattern = deepest })
	end)

	check("the deepest pattern the rules admit is admitted", accepted)

	if accepted then
		local ran, from = pcall(function()
			return string.find(string.rep("a", 32), `^{(schema :: any).pattern}$`)
		end)

		check("and the matcher runs it over a value that takes every item", ran and from == 1)
	end

	rejects("one more quantified item is past the cost rule, whatever the depth", function()
		t.string(0, 33, { pattern = deepest .. "a?" })
	end)

	--[[ The measurement the bound rests on, so that a runtime whose matcher gives out sooner says
	     so here: 199 optional items match, and 81 is what the pattern above needs. ]]
	local shallow = pcall(function()
		return string.find(string.rep("a", 199), `^{string.rep("a?", 199)}$`)
	end)

	check("the matcher itself goes 199 deep", shallow)
end

-- ---------------------------------------------------------------------------------------------
-- A declaration's error names the declaration's line (M6 audit, DOC-6)
-- ---------------------------------------------------------------------------------------------

--[[
	`check` raised at a fixed level, 3, and `src/types` is `--!optimize 2`: `check` is inlined into the
	constructor that calls it, the level lands one frame too far out, and a bad range reported the
	line that *called the function the declaration is in* — or, at a module's top level, no line at
	all. Called through a helper (`sortedKeys`, `refineText`, `checkDefault`) the same number
	happened to be right, which is how it went unnoticed.

	Each body below makes its mistake on its own first line, so the line the error has to name is
	one past the line the body starts on. `nested` is the case that reported a wrong line as the
	right one: the mistake is two lines in, inside a function the body then calls.
]]
local HERE = debug.info(1, "s") :: string

local function blames(name: string, body: () -> (), offset: number?)
	local expected = (debug.info(body, "l") :: number) + (offset or 1)
	local ok, message = pcall(body)
	local text = tostring(message)
	local at = string.match(text, ":(%d+): %[netweave%]")

	check(`{name}: raises`, not ok)
	check(`{name}: names this file, not "{string.sub(text, 1, 60)}"`, string.find(text, HERE, 1, true) == 1)
	check(`{name}: names line {expected}, not {tostring(at)}`, tonumber(at) == expected)
end

blames("a range, raised straight from the callable", function()
	invalid.u8(5, 1)
end)

blames("a struct field, raised straight from t.struct", function()
	invalid.struct({ a = 5 })
end)

blames("a map key, raised straight from t.map", function()
	invalid.map(t.vector3, t.u8)
end)

blames("an array length, raised straight from t.array", function()
	invalid.array(t.u8, -1)
end)

blames("a vector component, raised straight from the callable", function()
	invalid.vector3(5)
end)

blames("a struct key, raised one helper down", function()
	invalid.struct({ t.u8 })
end)

blames("a string option, raised one helper down", function()
	invalid.string(0, 5, { nope = true })
end)

blames("an optional's default, raised one helper down", function()
	invalid.optional(t.u8, "x")
end)

blames("a default on a kind that takes none, which was an error() of its own", function()
	invalid.optional(t.vector3, 1)
end)

blames("a set's count, raised from t.set and not from the t.map it calls", function()
	invalid.set(t.u8, -1)
end)

blames("a mistake inside a function that is called from another line", function()
	local function declare()
		return invalid.u8(5, 1)
	end

	return declare()
end, 2)

-- ---------------------------------------------------------------------------------------------

if failures > 0 then
	error(`{failures} runtime type assertions failed`)
end

print("OK      types_runtime")

return true
