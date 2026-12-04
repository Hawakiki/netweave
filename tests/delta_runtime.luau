--!strict

--[[
	Patches, under lune.

		lune run tests/delta_runtime

	One property carries this file: **`apply(base, diff(base, next))` is `next`**, over the same
	sixteen schemas `ir_runtime` uses for the ceiling — chosen because between them they open a
	bitfield everywhere a bitfield can open, which is where a derived layout is most likely to
	number something wrong.

	The rest is the two things a property test of a diff cannot see. That an unchanged value writes
	**nothing**, because a patch of nothing is the absence of a packet rather than an empty one. And
	that the bytes are actually fewer, because a delta that is correct and larger than a resend is a
	delta nobody should send.

	**The failure-path floor is low here on purpose, and `CLAUDE.md` §9 is the reason rather than the
	excuse.** Computing a difference between two values the game already owns has one correct answer
	and no adversary — the same shape as `ir_runtime`, which sits at 13% and is right to. Nothing in
	this file reads a byte a peer chose. The adversarial half of replication is a malformed or
	replayed *patch* on the receive path, which is `tests/replication_runtime.luau` in phase 6 and
	where `PLAN-M4` acceptance 11 applies. Padding this file to a number would be the failure mode
	§9 names.
]]

local Buffer = require("../src/codec/Buffer")
local Delta = require("../src/replication/Delta")
local Ir = require("../src/codec/Ir")
local Serdes = require("../src/codec/Serdes")
local harness = require("./harness")
local t = require("../src/types")

--[[
	~~0.1~~ **0.03, which is the honest share.** M4-1 re-read every failure-path tag in this file and found
	the floor met by tagging removal packets and "an equal union writes nothing" as failure-path. PLAN-M4-BUG D-5: a floor met by relabelling is lowered
	to what the file measures, not defended; the number here is what counting only refusals, bounds,
	hostile input and failure isolation gives, and it moves up when real refusal cases are written.
]]
local suite = harness.suite("delta_runtime", 0.03)
local check, equals = suite.check, suite.equals

--[[ Structural equality, because a merged value shares subtrees with its baseline and is a fresh
     table wherever the patch touched. Identity is exactly what must not be asserted. ]]
local function deepEquals(a: any, b: any): boolean
	if a == b then
		return true
	end

	if typeof(a) == "buffer" and typeof(b) == "buffer" then
		local length = buffer.len(a)
		return length == buffer.len(b) and buffer.readstring(a, 0, length) == buffer.readstring(b, 0, length)
	end

	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end

	for key, value in a do
		if not deepEquals(value, b[key]) then
			return false
		end
	end

	for key in b do
		if a[key] == nil then
			return false
		end
	end

	return true
end

--[[ A value for this schema. `variant` picks between two shapes so a pair differs everywhere it
     can — a diff that only ever sees one field move would not exercise the numbering. ]]
local function valueOf(descriptor: any, variant: number): any
	local kind = descriptor.kind

	if kind == "boolean" then
		return variant == 1
	elseif kind == "number" then
		local low = descriptor.min or 0
		local high = descriptor.max or 100
		return if variant == 1 then low else high
	elseif kind == "string" then
		return string.rep(if variant == 1 then "a" else "b", math.min(descriptor.max or 3, 3))
	elseif kind == "buffer" then
		local out = buffer.create(math.min(descriptor.max or 2, 2))
		buffer.writeu8(out, 0, variant)
		return out
	elseif kind == "enum" then
		local variants = descriptor.variants
		return variants[if variant == 1 then 1 else #variants]
	elseif kind == "optional" then
		--[[ One side absent, so every optional in the list exercises removal in one direction and
		     arrival in the other. ]]
		return if variant == 1 then nil else valueOf(descriptor.inner, variant)
	elseif kind == "array" then
		local out = {}
		local low = descriptor.min or 0
		local high = descriptor.max or 3

		--[[ An exact-length array has one legal length, and it is the case whose positions unroll
		     into the enclosing scope rather than opening one each — so it has to be in the list at
		     its own length or it is not the control it was put there to be. ]]
		local count = if low == high
			then low
			else math.min(high, math.max(low, if variant == 1 then 2 else 3))

		--[[ Every element takes the array's own variant rather than alternating, because an
		     alternating `t.array(t.optional(T))` is a **sparse** array and `#` on one of those
		     depends on how it was built: `{1, nil, 3}` written as a literal is length three and the
		     same table filled by assignment is length one. The encoder handles either honestly, so
		     this is a hazard for test data rather than a defect — and generating a hole would be
		     testing Luau's array part, not the diff. ]]
		for index = 1, count do
			out[index] = valueOf(descriptor.element, variant)
		end

		return out
	elseif kind == "map" then
		local out = {}

		for index = 1, 3 do
			out[string.format("%03d", index)] = valueOf(descriptor.value, if index == 2 then 1 else variant)
		end

		return out
	elseif kind == "struct" then
		local out = {}

		for name, field in descriptor.fields do
			out[name] = valueOf(field, variant)
		end

		return out
	elseif kind == "union" then
		--[[ The first branch against the last, so a pair differs by *which branch* as well as by
		     what is in it — a union whose two sides always take the same branch would not exercise
		     the tag at all. ]]
		local variants = descriptor.variants
		local name = variants[if variant == 1 then 1 else #variants]

		return { tag = name, value = valueOf(descriptor.branches[name], variant) }
	end

	return nil
end

--[[ Write a patch and read it back against the baseline, through the real buffer. ]]
local function roundTrip(delta: Delta.Delta, base: any, next_: any): (boolean, any)
	Buffer.take()
	Buffer.load(nil)

	local wrote = delta.write(base, next_)
	local packed = Buffer.take()

	if not wrote then
		equals("a patch that changed nothing wrote nothing", buffer.len(packed), 0)
		return false, base
	end

	Buffer.beginRead(packed, nil)
	local merged = delta.apply(base)

	check("the patch was read to its end", Buffer.remaining() == 0)
	return true, merged
end

-- ---------------------------------------------------------------------------------------------
-- The property, over every place a bitfield can open
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	local schemas: { { name: string, schema: any } } = {
		{ name = "a bare number", schema = t.u8 },
		{ name = "a struct of scalars", schema = t.struct({ a = t.u8, b = t.u16 }) },
		{ name = "flags at the root", schema = t.struct({ a = t.boolean, b = t.boolean, n = t.u8 }) },
		{ name = "an optional at the root", schema = t.struct({ n = t.optional(t.u8) }) },
		{ name = "a string", schema = t.string(0, 200) },
		{ name = "an array of scalars", schema = t.array(t.u8, 0, 10) },
		{ name = "a fixed array of scalars", schema = t.array(t.u8, 10, 10) },
		{ name = "an array of booleans", schema = t.array(t.boolean, 0, 10) },
		{ name = "an array of optionals", schema = t.array(t.optional(t.u8), 10) },
		{
			name = "an array of structs carrying a flag",
			schema = t.array(t.struct({ f = t.boolean, x = t.u8 }), 0, 10),
		},
		{
			name = "an array of structs carrying an enum",
			schema = t.array(t.struct({ e = t.enum({ a = true, b = true, c = true }), x = t.u8 }), 0, 8),
		},
		{ name = "an array of arrays of booleans", schema = t.array(t.array(t.boolean, 0, 4), 0, 4) },
		{ name = "a map to booleans", schema = t.map(t.string(0, 4), t.boolean) },
		{
			name = "a map to structs carrying a flag",
			schema = (t.map :: any)(t.string(0, 4), t.struct({ f = t.boolean, x = t.u8 })),
		},
		{
			name = "a struct holding an array of flagged elements",
			schema = t.struct({ n = t.u8, list = t.array(t.boolean, 0, 12) }),
		},
		{ name = "a fixed array of booleans", schema = t.array(t.boolean, 8, 8) },

		--[[ A union is replaced whole by the derivation — `patchNode` recurses into structs and
		     wraps everything else in an optional — so what these check is that the whole value
		     survives the trip, tag included, through both the branch that carries flags and the one
		     that carries only bytes. ]]
		{ name = "a union of scalars", schema = t.union({ a = t.u8, b = t.u16 }) },
		{
			name = "a union of structs carrying flags",
			schema = t.union({
				a = t.struct({ f = t.boolean, x = t.u8 }),
				b = t.struct({ g = t.boolean, y = t.u16 }),
			}),
		},
		{
			name = "a struct holding a union",
			schema = t.struct({ n = t.u8, act = t.union({ a = t.u8, b = t.u16 }) }),
		},

		--[[ Not in the ceiling list, and the reason patches exist: a struct deep enough that a
		     nested bit has to mean "something below moved". ]]
		{
			name = "a nested struct",
			schema = t.struct({
				pos = t.struct({ x = t.f32, y = t.f32 }),
				hp = t.u8,
				tag = t.optional(t.string(0, 8)),
			}),
		},
	}

	for _, case in schemas do
		local delta = Delta.build(Ir.lower(case.schema))

		local a = valueOf(case.schema, 1)
		local b = valueOf(case.schema, 2)

		--[[ Forward, backward, and to itself. Backward matters because it is the direction that
		     removes: every optional in the list is present in `b` and absent in `a`. ]]
		local _, forward = roundTrip(delta, a, b)
		check(`{case.name}: base to next`, deepEquals(forward, b))

		local _, backward = roundTrip(delta, b, a)
		check(`{case.name}: next back to base`, deepEquals(backward, a))

		local moved = roundTrip(delta, b, b)
		check(`{case.name}: a value against itself is not a patch`, not moved)
	end
end

-- ---------------------------------------------------------------------------------------------
-- The bytes, which are the reason for any of it
-- ---------------------------------------------------------------------------------------------

do
	local schema = t.struct({
		a = t.u8,
		b = t.u8,
		c = t.u8,
		d = t.u8,
		e = t.u8,
		f = t.u8,
		g = t.u8,
		h = t.u8,
		i = t.u8,
		j = t.u8,
		k = t.u8,
		l = t.u8,
	})

	local delta = Delta.build(Ir.lower(schema))
	local codec = Serdes.fromSchema(schema)

	local base = valueOf(schema, 1)
	local next_ = table.clone(base)
	next_.g = 200

	Buffer.take()
	Buffer.load(nil)
	check("one field moved", delta.write(base, next_))
	local patched = buffer.len((Buffer.take()))

	Buffer.load(nil)
	codec.write(next_)
	local whole = buffer.len((Buffer.take()))

	--[[ Twelve bits of "which one" in two bytes, then the byte that moved. The claim in
	     `Ir.patch`'s docstring, asserted rather than asserted-about. ]]
	equals("a twelve-field struct with one field moved costs three bytes", patched, 3)
	equals("against twelve for the whole thing", whole, 12)
end

-- ---------------------------------------------------------------------------------------------
-- Removal, which is the case a patch table cannot express
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	local schema = t.struct({ hp = t.u8, target = t.optional(t.u16) })
	local delta = Delta.build(Ir.lower(schema))

	local held = { hp = 10, target = 900 }
	local dropped = { hp = 10 }

	local wrote, merged = roundTrip(delta, held, dropped)

	check("dropping an optional is a change", wrote)
	equals("and the key is gone rather than nil-valued", merged.target, nil)
	check("with nothing else touched", merged.hp == 10)

	--[[ The other direction, so "changed" and "present" are shown to be two bits rather than one
	     read twice. ]]
	local _, back = roundTrip(delta, dropped, held)
	equals("and it comes back", back.target, 900)

	--[[ An optional that was absent and stays absent is not a change, which is the assertion that
	     fails if the outer bit is being read as presence. ]]
	local still = roundTrip(delta, dropped, { hp = 10 })
	check("absent to absent is not a change", not still)

	local moved = roundTrip(delta, held, { hp = 11, target = 900 })
	check("and a sibling moving does not disturb it", moved)
end

do
	--[[
		An optional with a default: absent and the default are one value to the reader, so they are
		one value to the differ — a game that leaves the field out and then sets it to the default
		has not moved it — and a patch back to the default merges as the default, not as nil
		(`PLAN-M5` phase 5).
	]]
	local schema = t.struct({ hp = t.u8, speed = t.optional(t.u8, 16) })
	local delta = Delta.build(Ir.lower(schema))

	local absent = { hp = 10 }
	local written = { hp = 10, speed = 16 }
	local faster = { hp = 10, speed = 20 }

	check("absent to the default is not a change", not roundTrip(delta, absent, written))
	check("nor the default to absent", not roundTrip(delta, written, absent))

	local wrote, merged = roundTrip(delta, written, faster)
	check("the default to a value is a change", wrote)
	equals("and the value arrives", merged.speed, 20)

	local back, restored = roundTrip(delta, faster, absent)
	check("a value back to absent is a change", back)
	equals("and it merges as the default, not as nil", restored.speed, 16)

	--[[ A literal never moves, and a set replaces whole like the map it is. ]]
	local tagged = t.struct({ version = t.literal("v3"), unlocked = t.set(t.u8) })
	local tags = Delta.build(Ir.lower(tagged))

	check(
		"a literal is never a change",
		not roundTrip(
			tags,
			{ version = "v3", unlocked = { [1] = true } },
			{ version = "v3", unlocked = { [1] = true } }
		)
	)

	local grew, more = roundTrip(
		tags,
		{ version = "v3", unlocked = { [1] = true } },
		{ version = "v3", unlocked = { [1] = true, [2] = true } }
	)
	check("an entry added to a set is a change", grew)
	check("and the set arrives whole", more.unlocked[1] == true and more.unlocked[2] == true)
	equals("with the literal beside it", more.version, "v3")
end

do
	--[[
		The same rule where **a value is falsy and is not the default**.

		The differ folds an absent side into the default with `if a == nil`, and the test above only
		ever hands it 16 and 20. Written `if not a`, a field that is `false` reads as absent, becomes
		the default `true`, and the change to or from `false` is "the same" — a patch that is never
		written, with nothing refused and nothing reported. `0` is the same hole for a build that
		treats it as absent. All four survived every suite (issue #14), so each direction is asked:
		the old side and the new side are separate lines.
	]]
	local schema = t.struct({ hp = t.u8, on = t.optional(t.boolean, true), speed = t.optional(t.u8, 16) })
	local delta = Delta.build(Ir.lower(schema))

	local off, merged = roundTrip(delta, { hp = 1, on = true }, { hp = 1, on = false })
	check("the default to false is a change", off)
	equals("and false arrives, not the default", merged.on, false)

	local on, restored = roundTrip(delta, { hp = 1, on = false }, { hp = 1 })
	check("false back to absent is a change", on)
	equals("and it merges as the default", restored.on, true)

	local stopped, still = roundTrip(delta, { hp = 1, speed = 16 }, { hp = 1, speed = 0 })
	check("the default to 0 is a change", stopped)
	equals("and 0 arrives, not the default", still.speed, 0)

	local started, moving = roundTrip(delta, { hp = 1, speed = 0 }, { hp = 1 })
	check("0 back to absent is a change", started)
	equals("and it merges as the default", moving.speed, 16)

	check(
		"false to false is not a change",
		not roundTrip(delta, { hp = 1, on = false }, { hp = 1, on = false })
	)
	check("nor 0 to 0", not roundTrip(delta, { hp = 1, speed = 0 }, { hp = 1, speed = 0 }))
end

do
	--[[
		And where **the default itself is falsy**, which is the other end of the same test: the
		differ picks the with-default comparison by `default ~= nil`. `if default` sends a `false`
		default down the without-default one, where absent and `false` are two values — so a game
		that leaves the field out and then writes its default sends a patch every time it does, for
		a field the reader already holds (issue #14). Correct on arrival, which is why no round trip
		noticed; the assertion is that nothing is written.
	]]
	local schema = t.struct({ hp = t.u8, on = t.optional(t.boolean, false), count = t.optional(t.u8, 0) })
	local delta = Delta.build(Ir.lower(schema))

	check(
		"absent to a default of false is not a change",
		not roundTrip(delta, { hp = 1 }, { hp = 1, on = false })
	)
	check("nor false to absent", not roundTrip(delta, { hp = 1, on = false }, { hp = 1 }))
	check("absent to a default of 0 is not a change", not roundTrip(delta, { hp = 1 }, { hp = 1, count = 0 }))
	check("nor 0 to absent", not roundTrip(delta, { hp = 1, count = 0 }, { hp = 1 }))

	local wrote, merged = roundTrip(delta, { hp = 1 }, { hp = 1, on = true, count = 3 })
	check("absent to a value is still a change", wrote)
	check("and both values arrive", merged.on == true and merged.count == 3)

	local back, restored = roundTrip(delta, { hp = 1, on = true, count = 3 }, { hp = 1 })
	check("a value back to absent is a change", back)
	equals("and it merges as false, not as nil", restored.on, false)
	equals("and as 0, not as nil", restored.count, 0)
end

do
	--[[
		**An exact array of optionals is compared position by position, never by `#`** (M6 audit
		REPL-1).

		`t.array(t.optional(T), n)` is the one array that may have holes, and `#` over a table with a
		hole is a border the VM chooses. The comparison asked `#` and walked to it; the writer and the
		tick's own gate walk the declared count. So an inventory filled by assignment — slot 1, then
		slot 4 — measured 1, a change to slot 4 was "the same", and no patch was written: the client
		kept the old slot for as long as the border stayed where it was, with nothing said on either
		side and the tick trying again every frame.

		Built by assignment on purpose. `{ 1, nil, nil, 5 }` as a literal sizes its array part to
		four and measures 4, which is why the round-trip property above — and every suite — passed.
	]]
	local schema = t.struct({ hp = t.u8, slots = t.array(t.optional(t.u8), 4) })
	local delta = Delta.build(Ir.lower(schema))

	local function sparse(first: number?, fourth: number?): { number? }
		local slots: { number? } = {}

		slots[1] = first
		slots[4] = fourth

		return slots
	end

	local held = { hp = 10, slots = sparse(1, 5) }

	--[[ The premise, asserted so that a VM which measures this table differently fails here rather
	     than letting everything below pass for another reason. ]]
	equals("an array filled by assignment has its border at the first hole", #held.slots, 1)

	local wrote, merged = roundTrip(delta, held, { hp = 10, slots = sparse(1, 6) })

	check("an element past the border that changed is a change", wrote)
	equals("and it arrives", merged.slots[4], 6)
	equals("beside the one before the hole", merged.slots[1], 1)

	local cleared, emptied = roundTrip(delta, merged, { hp = 10, slots = sparse(1, nil) })

	check("an element past the border going away is a change", cleared)
	equals("and it is gone", emptied.slots[4], nil)

	local filled, back = roundTrip(delta, emptied, { hp = 10, slots = sparse(1, 7) })

	check("and so is one arriving there", filled)
	equals("which arrives", back.slots[4], 7)

	check(
		"the same sparse array, built again, is not a change",
		not roundTrip(delta, held, { hp = 10, slots = sparse(1, 5) })
	)

	--[[ An optional with a default is the same walk with a different word for absent. ]]
	local preset = Delta.build(Ir.lower(t.struct({ slots = t.array(t.optional(t.u8, 0), 4) })))
	local raised, level = roundTrip(preset, { slots = sparse(1, nil) }, { slots = sparse(1, 9) })

	check("a defaulted element past the border is a change too", raised)
	equals("and arrives", level.slots[4], 9)
	check(
		"while the default written out there is not",
		not roundTrip(preset, { slots = sparse(1, nil) }, { slots = sparse(1, 0) })
	)

	--[[
		What the length test was right about, kept without asking `#`: an exact array whose element
		is *not* an optional is refused by its writer at any length but its own, and a value with one
		element too many has to reach that writer to be refused.
	]]
	suite.failing()

	local fixed = Delta.build(Ir.lower(t.struct({ hp = t.u8, row = t.array(t.u8, 4) })))

	Buffer.take()
	Buffer.load(nil)

	local wroteLong, said = pcall(
		fixed.write,
		{ hp = 1, row = { 1, 2, 3, 4 } },
		{ hp = 1, row = { 1, 2, 3, 4, 5 } }
	)

	check("one element too many in an exact array still reaches the writer", not wroteLong)
	check(
		"which refuses it by its length",
		string.find(tostring(said), "array must hold exactly 4, got 5", 1, true) ~= nil
	)

	Buffer.take()
	Buffer.load(nil)

	suite.passing()
end

do
	--[[ A nested struct nothing touched comes back **by reference**. That is not a micro-optimisation
	     to assert for its own sake: it is what makes a patch cheap on the receive side, and the
	     alternative — cloning every level on every patch — is the allocation this module exists to
	     avoid. ]]
	local schema = t.struct({
		left = t.struct({ x = t.u8, y = t.u8 }),
		right = t.struct({ x = t.u8, y = t.u8 }),
	})

	local delta = Delta.build(Ir.lower(schema))

	local base = { left = { x = 1, y = 2 }, right = { x = 3, y = 4 } }
	local next_ = { left = { x = 1, y = 2 }, right = { x = 3, y = 9 } }

	local _, merged = roundTrip(delta, base, next_)

	check("the merged value is correct", deepEquals(merged, next_))
	check("the untouched half is the same table", rawequal(merged.left, base.left))
	check("the touched half is a new one", not rawequal(merged.right, base.right))
	check("and the baseline was not mutated", base.right.y == 4)
end

do
	--[[ A patch is `counted` framing and its ceiling has to hold, the same as any other payload —
	     otherwise a replicated channel would refuse its own patches at stage `budget`, which is the
	     defect M3 phase 9 found in `Ir.ceiling` and the reason this is asserted here too. ]]
	local schema = t.struct({ a = t.boolean, list = t.array(t.boolean, 0, 12), n = t.u16 })
	local delta = Delta.build(Ir.lower(schema))

	local base = { a = false, list = {}, n = 0 }
	local next_ = { a = true, list = { true, false, true }, n = 65535 }

	Buffer.take()
	Buffer.load(nil)
	delta.write(base, next_)

	local size = buffer.len((Buffer.take()))
	check(
		`a maximal patch of {size} bytes fits under a ceiling of {delta.layout.maxSize}`,
		size <= delta.layout.maxSize
	)
end

-- ---------------------------------------------------------------------------------------------
-- A subject that arrived, and one that went away
-- ---------------------------------------------------------------------------------------------

suite.passing()

do
	--[[
		The two things the root bit is for, and the reason replication needs no second packet shape.

		**A snapshot is a change against nothing.** `write(nil, value)` finds every field different
		and writes all of them, which is what a client with no baseline needs — and it costs what a
		whole encode would have, because the patch's flags fit in the byte the schema's own flags
		were already using.
	]]
	local schema = t.struct({
		hp = t.u8,
		gold = t.u16,
		tag = t.optional(t.u8),
		pos = t.struct({ x = t.u8, y = t.u8 }),
	})

	local delta = Delta.build(Ir.lower(schema))
	local codec = Serdes.fromSchema(schema)
	local value = { hp = 7, gold = 900, tag = nil, pos = { x = 3, y = 4 } }

	Buffer.take()
	Buffer.load(nil)
	check("a value against nothing is a change", delta.write(nil, value))
	local arrival = buffer.len((Buffer.take()))

	Buffer.load(nil)
	codec.write(value)
	local snapshot = buffer.len((Buffer.take()))

	equals("and costs what the whole value would have", arrival, snapshot)

	--[[ It has to round-trip against nothing too, or a client's first packet would leave it with a
	     table missing whatever the differ decided was equal to nil. ]]
	Buffer.load(nil)
	delta.write(nil, value)
	local packed = Buffer.take()
	Buffer.beginRead(packed, nil)
	local arrived: any = delta.apply(nil)

	check("and rebuilds the whole value", deepEquals(arrived, value))
	equals("including an optional that is absent", arrived.tag, nil)
end

suite.passing()

do
	local schema = t.struct({ hp = t.u8, gold = t.u16 })
	local delta = Delta.build(Ir.lower(schema))
	local held = { hp = 5, gold = 10 }

	--[[ **Gone.** The root bit clear, and no body at all — which is the packet `PLAN-M4` D-4 needs
	     for "one leaving needs to be told to forget", and which would otherwise have been a second
	     shape on the wire with a discriminator in front of both. ]]
	Buffer.take()
	Buffer.load(nil)
	check("a value going away is a change", delta.write(held, nil))
	local removal = buffer.len((Buffer.take()))

	Buffer.load(nil)
	delta.write(nil, held)
	local arrival = buffer.len((Buffer.take()))

	check(`a removal of {removal} bytes is smaller than the arrival of {arrival}`, removal < arrival)

	Buffer.load(nil)
	delta.write(held, nil)
	local packed = Buffer.take()
	Buffer.beginRead(packed, nil)

	equals("and reads back as nothing", delta.apply(held), nil)

	--[[ Telling a client that nothing is gone is the same packet as telling it nothing changed, so
	     it has to be refused here rather than written — otherwise every tick would carry one
	     removal per subject no client has ever seen. ]]
	Buffer.load(nil)
	check("nothing to nothing is not a change", not delta.write(nil, nil))
	equals("and wrote nothing", buffer.len((Buffer.take())), 0)

	--[[ And the arrival of a subject whose fields are *all* absent still has to arrive, or the
	     client never learns it exists. This is the one case where the differ finds nothing and the
	     packet is sent anyway. ]]
	local sparse = t.struct({ a = t.optional(t.u8), b = t.optional(t.u8) })
	local thin = Delta.build(Ir.lower(sparse))

	Buffer.load(nil)
	check("a subject with nothing set still arrives", thin.write(nil, {}))

	local empty = Buffer.take()
	Buffer.beginRead(empty, nil)
	local seen = thin.apply(nil)

	check("and reads back as a value rather than a removal", seen ~= nil)
	equals("with nothing in it", next(seen :: any), nil)

	Buffer.load(nil)
end

do
	--[[
		**The same arrival, one level down, which could never happen.**

		`{ n = 1, extra = {} }` where `extra` holds only optionals: the differ finds nothing inside
		`extra`, so its bit stays clear, and the merger read a clear bit against no baseline as a hole
		and refused the packet. Through the tick that is a client giving the channel up, asking again,
		and being sent the same two bytes — one channel resend per `resyncTicks`, on a value the
		schema accepts (`PLAN-M6`, found while fixing the resync loop;
		`tests/replication_runtime.luau` counts the asks).

		The reader was the side that was wrong, so **the bytes are pinned here as well as the value**:
		a later repair that set the bit instead would change what a v1 writer produces, and this is
		the assertion that says so.

		~~It said so.~~ The owner chose that change under `PLAN-M6` D-2, for a different defect: a
		snapshot folded into a value the receiver still held kept the optionals it did not carry. A
		change against nothing now sets every bit — the nested struct's, and the optional's as
		"changed, not there now" — in the same two bytes. So the pin below is the new flag byte, and
		the bytes a writer sent before it are read by hand underneath ~~: the reader's blank path,
		which no v1 writer reaches any more, is what still reads them, and a patch against a baseline
		this endpoint has lost is the same bytes.~~

		**And refused, since `PLAN-M6` D-18.** Those bytes are also a patch's — `n` moved, `extra`
		left alone — and against nothing a patch is refused whatever it happens to carry, because
		with every bit set by the writer a clear one can only mean "left to the baseline". The blank
		path that read them is gone from `Delta`. What that costs is one ask: an endpoint handed
		these bytes with nothing under them drops the subject and asks for the channel when its gap
		passes, and a writer since D-14 answers with `0x17`. A writer from before D-14 would answer
		with the same two bytes again — but the two ends of a game are one build of this library, so
		there is no such writer to meet this reader.
	]]
	local optional = t.optional(t.u8)

	local function arrive(schema: any, value: any): (any, string?, buffer)
		local delta = Delta.build(Ir.lower(schema))

		Buffer.take()
		Buffer.load(nil)
		check("a value against nothing is written", delta.write(nil, value))

		local packed = Buffer.take()

		Buffer.beginRead(packed, nil)

		local arrived, refused = delta.apply(nil)

		check("and read to its end", Buffer.remaining() == 0)
		Buffer.load(nil)

		return arrived, refused, packed
	end

	local schema = t.struct({ n = t.u8, extra = t.struct({ a = optional }) })
	local arrived, refused, packed = arrive(schema, { n = 1, extra = {} })

	equals("a nested struct with nothing set is not a reason to refuse the subject", refused, nil)
	check("the subject arrives", deepEquals(arrived, { n = 1, extra = {} }))
	check("with the nested struct there", arrived ~= nil and type(arrived.extra) == "table")
	equals("and nothing in it", if arrived then next(arrived.extra) else 0, nil)

	equals("it is the two bytes it always was", buffer.len(packed), 2)
	equals(
		"~~the root's bit and the scalar's, and not the nested struct's~~ every bit, since D-2",
		buffer.readu8(packed, 0),
		0x17
	)

	local before = buffer.create(2)
	buffer.writeu8(before, 0, 0x11)
	buffer.writeu8(before, 1, 1)

	suite.failing()

	Buffer.beginRead(before, nil)

	local fromBefore, refusedBefore = Delta.build(Ir.lower(schema)).apply(nil)

	Buffer.load(nil)
	equals(
		"~~the bytes a writer sent before D-2 are read to their end~~ the bytes a writer sent before D-2 are nothing against nothing",
		fromBefore,
		nil
	)
	check(
		"~~and are not a reason to refuse the subject~~ and are refused for want of a baseline",
		refusedBefore ~= nil and string.find(refusedBefore, "no baseline", 1, true) ~= nil
	)

	--[[ ~~Arriving as the same value.~~ They are a patch, and over a value they still read as one:
	     `n` moved, and the struct they left alone is the one that was there. ]]
	Buffer.beginRead(before, nil)

	local overValue, refusedOver = Delta.build(Ir.lower(schema)).apply({ n = 9, extra = { a = 4 } })

	check("over a value the same bytes are read to their end", Buffer.remaining() == 0)
	Buffer.load(nil)
	equals("without a refusal", refusedOver, nil)
	check("as the patch they are", deepEquals(overValue, { n = 1, extra = { a = 4 } }))

	suite.passing()

	--[[ What was built is a baseline like any other: the next change folds into it, in both
	     directions. ]]
	local delta = Delta.build(Ir.lower(schema))

	local filled, held = roundTrip(delta, arrived, { n = 1, extra = { a = 4 } })
	check("a field arriving inside it is a change", filled)
	check("that merges", deepEquals(held, { n = 1, extra = { a = 4 } }))

	local emptied, back = roundTrip(delta, held, { n = 1, extra = {} })
	check("and so is it going away again", emptied)
	check("leaving the struct, empty", deepEquals(back, { n = 1, extra = {} }) and back.extra ~= nil)

	--[[ Two arrivals through one `Delta` are two tables. The client freezes what it is handed, and a
	     shared one would be one table under every subject on the channel. ]]
	local function once(n: number): any
		Buffer.load(nil)
		delta.write(nil, { n = n, extra = {} })

		local sent = Buffer.take()

		Buffer.beginRead(sent, nil)

		local value = delta.apply(nil)

		Buffer.load(nil)
		return value
	end

	local second, third = once(2), once(3)

	check(
		"each arrival builds its own",
		second ~= nil and third ~= nil and not rawequal(second.extra, third.extra)
	)

	--[[ Two levels, and a blank struct beside a field that did move — the nested bit set, the one
	     below it clear. ]]
	local deep, deepRefused =
		arrive(t.struct({ n = t.u8, extra = t.struct({ deep = t.struct({ a = optional }) }) }), {
			n = 1,
			extra = { deep = {} },
		})

	equals("two levels of nothing are not refused either", deepRefused, nil)
	check("and both arrive", deepEquals(deep, { n = 1, extra = { deep = {} } }) and deep.extra.deep ~= nil)

	local mixed =
		t.struct({ n = t.u8, extra = t.struct({ a = optional, deep = t.struct({ b = optional }) }) })
	local beside, besideRefused = arrive(mixed, { n = 1, extra = { a = 3, deep = {} } })

	equals("nor a blank struct under one that moved", besideRefused, nil)
	check(
		"which arrives beside the field that did",
		deepEquals(beside, { n = 1, extra = { a = 3, deep = {} } }) and beside.extra.deep ~= nil
	)

	--[[ Absent and present-and-empty are two values where the struct is itself optional, and stay
	     two: that field is replaced whole, with its own presence bit, and never reaches the case
	     above. ]]
	local maybe = t.struct({ n = t.u8, extra = t.optional(t.struct({ a = optional })) })
	local without, _, withoutBytes = arrive(maybe, { n = 1 })
	local with, _, withBytes = arrive(maybe, { n = 1, extra = {} })

	equals("an optional struct that is absent arrives absent", without.extra, nil)
	check("and one that is there and empty arrives there", with.extra ~= nil and next(with.extra) == nil)
	check("as different bytes", buffer.readu8(withoutBytes, 0) ~= buffer.readu8(withBytes, 0))

	--[[ The controls: inside an array, a map or a union a struct is written whole by `Serdes`, which
	     has no bit meaning "untouched". These passed before, and are here so the shape is covered. ]]
	local rows = arrive(t.struct({ n = t.u8, list = t.array(t.struct({ a = optional }), 0, 4) }), {
		n = 1,
		list = { {}, {} },
	})
	check(
		"empty structs in an array arrive",
		deepEquals(rows, { n = 1, list = { {}, {} } }) and #rows.list == 2
	)

	--[[ Through `any` at the struct, as the map in the list at the top is: a field that is `any` is
	     not a netweave type to `t.struct`'s own payload function. ]]
	local keyed = arrive(
		(t.struct :: any)({ n = t.u8, by = (t.map :: any)(t.string(0, 4), t.struct({ a = optional })) }),
		{ n = 1, by = { k = {} } }
	)
	check("and in a map", deepEquals(keyed, { n = 1, by = { k = {} } }) and keyed.by.k ~= nil)

	local chosen =
		arrive(t.struct({ n = t.u8, act = t.union({ idle = t.struct({ a = optional }), go = t.u8 }) }), {
			n = 1,
			act = { tag = "idle", value = {} },
		})
	check("and in a union", chosen ~= nil and chosen.act.tag == "idle" and type(chosen.act.value) == "table")

	--[[
		**An optional with a default is the same question, and had the other wrong answer.** Absent
		and the default are one value to the differ, so a change against nothing never carries the
		field — and the merger answered nil where `Serdes` answers the default. Not refused: handed
		to a listener whose declaration types the field as never nil.
	]]
	local defaulted = t.struct({ hp = t.u8, speed = t.optional(t.u8, 16), on = t.optional(t.boolean, false) })
	local codec = Serdes.fromSchema(defaulted)

	Buffer.load(nil)
	codec.write({ hp = 1 })

	local whole = Buffer.take()

	Buffer.beginRead(whole, nil)

	local plain: any = codec.read()

	Buffer.load(nil)

	local unset = arrive(defaulted, { hp = 1 })

	equals("a default nobody set arrives as the default", unset.speed, 16)
	equals("a falsy one too", unset.on, false)
	check("which is what the whole-value reader makes of the same value", deepEquals(unset, plain))

	local set = arrive(defaulted, { hp = 1, speed = 16, on = false })
	check("and written out as the default, it is the same arrival", deepEquals(set, unset))

	local inside =
		arrive(t.struct({ n = t.u8, extra = t.struct({ speed = t.optional(t.u8, 16), a = optional }) }), {
			n = 1,
			extra = {},
		})
	check("a blank struct carries its defaults", deepEquals(inside, { n = 1, extra = { speed = 16 } }))

	--[[
		The refusal the blank must not swallow. One required leaf anywhere below and a clear bit
		against nothing is the hole it always was — here two levels down, under a struct whose other
		field is an optional.
	]]
	suite.failing()

	local guarded = Delta.build(Ir.lower(t.struct({
		n = t.u8,
		extra = t.struct({ a = optional, deep = t.struct({ x = t.u8 }) }),
	})))

	Buffer.load(nil)
	check(
		"a patch that leaves a sub-struct alone is written",
		guarded.write({ n = 1, extra = { deep = { x = 1 } } }, { n = 2, extra = { deep = { x = 1 } } })
	)

	local partial = Buffer.take()

	Buffer.beginRead(partial, nil)

	local holed, missing = guarded.apply(nil)

	equals("a sub-struct with a required field below is still nothing against no baseline", holed, nil)
	check("and still refused", missing ~= nil)

	--[[ The inner one alone untouched, under a struct the patch did reach. ]]
	Buffer.load(nil)
	guarded.write({ n = 1, extra = { deep = { x = 1 } } }, { n = 1, extra = { a = 5, deep = { x = 1 } } })

	local reached = Buffer.take()

	Buffer.beginRead(reached, nil)

	local _, below = guarded.apply(nil)
	check("and so is the one under a struct the patch did reach", below ~= nil)

	Buffer.beginRead(reached, nil)

	local merged, clean = guarded.apply({ n = 1, extra = { deep = { x = 1 } } })

	equals("while the same patch over its own baseline merges", clean, nil)
	check("into the value it describes", deepEquals(merged, { n = 1, extra = { a = 5, deep = { x = 1 } } }))

	--[[
		~~What it costs, stated rather than hidden. A patch written against a baseline this endpoint has
		lost, which happens to carry every required field, cannot be told from a snapshot — so where
		everything it left alone is optional, it merges. That was already true of a top-level optional
		(the first pair) and is now true of a struct of them (the second). `PLAN-M6` lists the same
		limit from the other side, as a snapshot folded into a baseline still held.~~

		**It can be told since D-14, and since `PLAN-M6` D-18 it is** (the M6 audit's REPL-7). A
		snapshot sets every presence bit, so a change with one clear is a patch, and against nothing
		a patch is refused — the optional it left alone is not "absent", it is "as you have it", and
		this endpoint has nothing. Both merges this block pinned are refusals now. What they cost
		while they were merges: a listener handed `{ n = 2 }` for a subject the server has only ever
		held as `{ n = 2, a = 5 }`, until the answer to the give-up landed.
	]]
	local flat = Delta.build(Ir.lower(t.struct({ n = t.u8, a = optional })))

	Buffer.load(nil)
	flat.write({ n = 1, a = 5 }, { n = 2, a = 5 })

	local stale = Buffer.take()

	Buffer.beginRead(stale, nil)

	local thin, thinRefused = flat.apply(nil)

	equals(
		"~~a patch carrying every required field merges into nothing~~ a patch carrying every required field is nothing against nothing",
		thin,
		nil
	)
	check(
		"~~without the optional it left alone~~ refused, for the optional it left to a baseline",
		thinRefused ~= nil and string.find(thinRefused, "no baseline", 1, true) ~= nil
	)

	Buffer.load(nil)
	delta.write({ n = 1, extra = { a = 5 } }, { n = 2, extra = { a = 5 } })

	local staleNested = Buffer.take()

	Buffer.beginRead(staleNested, nil)

	local hollow, hollowRefused = delta.apply(nil)

	equals(
		"~~and so does one that left a struct of optionals alone~~ and so is one that left a struct of optionals alone",
		hollow,
		nil
	)
	check(
		"~~as that struct with nothing in it~~ refused for the same reason",
		hollowRefused ~= nil and string.find(hollowRefused, "no baseline", 1, true) ~= nil
	)

	--[[ Over the value it was written against it is the patch it always was. ]]
	Buffer.beginRead(staleNested, nil)

	local folded, foldedRefused = delta.apply({ n = 1, extra = { a = 5 } })

	equals("the same patch over its baseline is not refused", foldedRefused, nil)
	check("and keeps the struct it left alone", deepEquals(folded, { n = 2, extra = { a = 5 } }))

	suite.passing()

	Buffer.load(nil)
end

do
	--[[
		**Against nothing, a change is whole only with every bit set** (`PLAN-M6` D-18).

		The two directions the rule has to hold in, over one schema that has every place a presence
		bit can sit and every kind of bit that is *not* one: **a snapshot is never refused, and a
		patch is never accepted.**

		The second kind is what makes the first worth asserting. A value's own bits — a boolean, an
		enum's index, whether an optional is there now, the per-position flags of an exact array —
		sit in the same bitfield as the "did it change" bits, and a snapshot of an all-zero value
		leaves every one of them clear. A reader that asked for *every* bit would refuse it. The set
		the reader asks for is the set the writer's snapshot sets, built by the same walk
		(`buildWhole`), so the first value below is the one that tells the two apart.
	]]
	local optional = t.optional(t.u8)

	--[[ Through `any`, as the map above is: a field that is `any` is not a netweave type to
	     `t.struct`'s own payload function. ]]
	local shape = (t.struct :: any)({
		n = t.u8,
		on = t.boolean,
		kind = t.enum({ a = true, b = true, c = true }),
		tag = optional,
		speed = t.optional(t.u8, 16),
		flag = t.optional(t.boolean),
		list = t.array(t.u8, 0, 4),
		slots = t.array(optional, 3),
		by = (t.map :: any)(t.string(0, 4), t.u8),
		act = t.union({ idle = t.struct({ a = optional }), go = t.u8 }),
		extra = t.struct({ a = optional, deep = t.struct({ b = optional, x = t.u8 }) }),
		maybe = t.optional(t.struct({ a = optional })),
	})

	local delta = Delta.build(Ir.lower(shape))

	--[[ Every value bit clear: false, the first variant, every optional absent, every container
	     empty. ]]
	local function zero(): any
		return {
			n = 0,
			on = false,
			kind = "a",
			list = {},
			slots = {},
			by = {},
			act = { tag = "go", value = 0 },
			extra = { deep = { x = 0 } },
		}
	end

	--[[ And every one set, differing from `zero` in every field at every level. ]]
	local function full(): any
		return {
			n = 9,
			on = true,
			kind = "c",
			tag = 7,
			speed = 3,
			flag = true,
			list = { 1, 2 },
			slots = { 1, 2, 3 },
			by = { k = 1 },
			act = { tag = "idle", value = { a = 2 } },
			extra = { a = 4, deep = { b = 5, x = 6 } },
			maybe = { a = 8 },
		}
	end

	--[[ What a reader makes of a value: the same, with the default where the defaulted optional is
	     absent. ]]
	local function read(value: any): any
		local out = table.clone(value)

		if out.speed == nil then
			out.speed = 16
		end

		return out
	end

	local function against(base: any, old: any, new: any): (any, string?)
		Buffer.take()
		Buffer.load(nil)
		delta.write(old, new)

		local packed = Buffer.take()

		Buffer.beginRead(packed, nil)

		local value, refused = delta.apply(base)

		Buffer.load(nil)
		return value, refused
	end

	for _, case in
		{
			{ name = "every value bit clear", value = zero() },
			{ name = "every value bit set", value = full() },
		}
	do
		local arrived, refused = against(nil, nil, case.value)

		equals(`a snapshot with {case.name} is not refused`, refused, nil)
		check("and is the value", deepEquals(arrived, read(case.value)))
	end

	--[[ A snapshot is whole whatever it is folded into, so the same two against a value that is held. ]]
	local over = against(full(), nil, zero())

	check("a snapshot over a held value is the snapshot", deepEquals(over, read(zero())))

	suite.failing()

	--[[
		One field moving, for every field there is, in both directions: twelve at the top, and the
		three below it. Each is a patch with one presence bit set of fifteen, and each is refused.
	]]
	local paths: { { string } } = {
		{ "n" },
		{ "on" },
		{ "kind" },
		{ "tag" },
		{ "speed" },
		{ "flag" },
		{ "list" },
		{ "slots" },
		{ "by" },
		{ "act" },
		{ "maybe" },
		{ "extra", "a" },
		{ "extra", "deep", "b" },
		{ "extra", "deep", "x" },
	}

	--[[ `into` with the field at `path` taken from `from`. Fresh tables down the path, so the two
	     values handed to the differ share nothing it could mistake for unchanged. ]]
	local function with(into: any, from: any, path: { string }): any
		local out = table.clone(into)
		local key = path[1]

		if #path == 1 then
			out[key] = from[key]
		else
			out[key] = with(into[key], from[key], { table.unpack(path, 2) })
		end

		return out
	end

	local refusedOne = 0
	local mergedOne = 0

	for _, path in paths do
		for _, pair in { { zero(), full() }, { full(), zero() } } do
			local old = pair[1]
			local new = with(old, pair[2], path)
			local value, refused = against(nil, old, new)

			if value == nil and refused ~= nil and string.find(refused, "no baseline", 1, true) then
				refusedOne += 1
			end

			--[[ The control: the same bytes over the value they were written against, as a reader
			     holds it. ]]
			local merged, clean = against(read(old), old, new)

			if clean == nil and deepEquals(merged, read(new)) then
				mergedOne += 1
			end
		end
	end

	equals(
		"a patch moving one field is refused against nothing, for every field and both ways",
		refusedOne,
		2 * #paths
	)
	equals("and merges over the value it was written against", mergedOne, 2 * #paths)

	--[[
		All but one, which is the patch most like a snapshot: fourteen bits of fifteen. These are the
		ones the rule before D-18 accepted whenever the field left alone was an optional — `tag`
		absent where the server holds 7, `speed` at its default where the server holds 3, a struct
		blank where it holds something.
	]]
	local refusedAllBut = 0

	for _, path in paths do
		for _, pair in { { zero(), full() }, { full(), zero() } } do
			local old = pair[1]
			local new = with(pair[2], old, path)
			local value, refused = against(nil, old, new)

			if value == nil and refused ~= nil and string.find(refused, "no baseline", 1, true) then
				refusedAllBut += 1
			end
		end
	end

	equals(
		"a patch moving every field but one is refused too, whichever one it leaves",
		refusedAllBut,
		2 * #paths
	)

	--[[ The three the old rule took for snapshots, by name, with what the listener would have been
	     handed. ]]
	local base = full()
	local leftTag, leftTagRefused = against(nil, base, with(zero(), base, { "tag" }))

	equals("leaving alone an optional the server holds is not that optional absent", leftTag, nil)
	check("it is a refusal", leftTagRefused ~= nil)

	local leftSpeed, leftSpeedRefused = against(nil, base, with(zero(), base, { "speed" }))

	equals("leaving alone a defaulted optional the server holds is not its default", leftSpeed, nil)
	check("it is a refusal too", leftSpeedRefused ~= nil)

	local leftInner, leftInnerRefused = against(nil, base, with(zero(), base, { "extra", "a" }))

	equals("leaving alone an optional inside a struct is not that struct without it", leftInner, nil)
	check("and neither is that", leftInnerRefused ~= nil)

	suite.passing()

	--[[ And the edge of the rule: a patch in which every field did move has every bit set, and is the
	     whole value — there is nothing it leaves to a baseline, so nothing is lost by reading it
	     against none. ]]
	local every, everyRefused = against(nil, zero(), full())

	equals("a patch that moves every field is not refused against nothing", everyRefused, nil)
	check("because it is the whole value", deepEquals(every, read(full())))

	--[[ A removal is one bit and no fields, and is read against anything. ]]
	local gone, goneRefused = against(nil, full(), nil)

	equals("a removal against nothing is still a removal", gone, nil)
	equals("not a refusal", goneRefused, nil)
end

do
	--[[
		**A change against nothing is the whole value, whatever it is folded into.**

		"Against nothing" is what the *sender* believes, and the receiver does not always agree: a
		resync honoured a window late lands on a client the first answer already refilled, and a
		client past `baselinesPerClient` is written whole every tick while holding the last one
		(`tests/replication_runtime.luau` runs both through the real tick). The differ, asked whether
		an absent optional had moved from nil, said no — so the snapshot left the bit clear, the
		reader took clear for *unchanged*, and the optional the server had cleared stayed on the
		client. `{ n = 2 }` over `{ n = 1, tag = 9 }` was `{ n = 2, tag = 9 }`, with nothing said
		(`PLAN-M6`, found with the resync fix).

		Every assertion that folds into a held value here fails against that writer.
	]]
	local schema = t.struct({ n = t.u8, tag = t.optional(t.u8) })
	local delta = Delta.build(Ir.lower(schema))

	local function take(old: any, new: any): buffer
		Buffer.take()
		Buffer.load(nil)
		delta.write(old, new)
		return (Buffer.take())
	end

	local whole = take(nil, { n = 2, tag = nil })

	Buffer.beginRead(whole, nil)
	local folded, refused = delta.apply({ n = 1, tag = 9 })

	equals("a change against nothing folds into a value that is there", refused, nil)
	equals("with the field it carries", folded.n, 2)
	equals("and without the optional the sender does not have", folded.tag, nil)

	--[[ The claim that this is nothing new on the wire, as bytes: the snapshot of a value with an
	     absent optional is the packet a patch clearing that optional and moving everything else
	     always was. Same bits, same length, read by the same reader. ]]
	local patch = take({ n = 1, tag = 9 }, { n = 2, tag = nil })

	equals(
		"it is byte for byte the patch that clears the optional",
		buffer.readstring(whole, 0, buffer.len(whole)),
		buffer.readstring(patch, 0, buffer.len(patch))
	)

	Buffer.load(nil)
	Serdes.fromSchema(schema).write({ n = 2, tag = nil })

	equals("and still costs what the whole value would have", buffer.len(whole), buffer.len((Buffer.take())))

	--[[ An optional with a default is the same hole with a different word for absent: the differ
	     compares nil and the default as one value, so a snapshot carrying either said "unchanged"
	     over a client holding neither. ]]
	local preset = Delta.build(Ir.lower(t.struct({ n = t.u8, mode = t.optional(t.u8, 5) })))

	local sends: { { n: number, mode: number? } } = { { n = 2 }, { n = 2, mode = 5 } }

	for _, sent in sends do
		Buffer.load(nil)
		preset.write(nil, sent)

		local packed = Buffer.take()
		Buffer.beginRead(packed, nil)

		local landed: any = preset.apply({ n = 1, mode = 7 })

		check(
			`a default {if sent.mode then "written out" else "left out"} replaces what was held`,
			landed ~= nil and landed.mode ~= 7
		)
	end

	--[[
		And one level down: a nested struct whose fields are all absent optionals. Against nothing
		the differ found nothing under it and left its bit clear, which a receiver holding the
		subject reads as "nothing under here moved" — so `extra = {}` over a held `extra = { a = 4 }`
		kept `a = 4`. (Against no baseline at all the same clear bit was a refusal, which is the
		second standing loop `PLAN-M6` lists and is the reader's to answer; with the bit set there is
		nothing for the reader to decide.)
	]]
	local nested = Delta.build(Ir.lower(t.struct({ n = t.u8, extra = t.struct({ a = t.optional(t.u8) }) })))

	Buffer.load(nil)
	nested.write(nil, { n = 1, extra = {} })

	local hollow = Buffer.take()
	Buffer.beginRead(hollow, nil)

	local over: any = nested.apply({ n = 1, extra = { a = 4 } })

	equals(
		"a nested struct with nothing set empties the one a held value has",
		if over then over.extra.a else 0,
		nil
	)

	Buffer.beginRead(hollow, nil)

	local arrived: any, lost = nested.apply(nil)

	equals("and arrives against nothing", lost, nil)
	check("as a struct that is there", arrived ~= nil and type(arrived.extra) == "table")
	equals("with nothing in it", if arrived then next(arrived.extra) else 0, nil)

	--[[
		What the differ's "nil has not moved from nil" also let through: a value missing a field the
		schema requires. It was written without the field, the receiver refused it for want of a
		baseline and asked again, and the answer was the same packet. The writer raises on it now, as
		it always has for the same value in a patch, and `Outbound.change` reports that at the sender.
	]]
	suite.failing()

	Buffer.load(nil)

	local wrote, said = pcall(delta.write, nil, { tag = 1 })

	check("a value missing a required field is refused by the writer against nothing", not wrote)
	check(
		"in the words a signal uses for it, naming the field",
		string.find(tostring(said), '[netweave] field "n" is missing', 1, true) ~= nil
	)

	Buffer.take()
	Buffer.load(nil)

	--[[ A nested struct the game left out reaches the leaves as nil, so the name is the path. ]]
	local required = Delta.build(Ir.lower(t.struct({ n = t.u8, e = t.struct({ a = t.u8 }) })))
	local wroteNested, saidNested = pcall(required.write, nil, { n = 1 })

	check("one level down too", not wroteNested)
	check(
		"naming the field by its path",
		string.find(tostring(saidNested), '[netweave] field "e.a" is missing', 1, true) ~= nil
	)

	Buffer.take()
	Buffer.load(nil)

	--[[
		The same mistake in a **patch** — a required field set to nil on a subject the client already
		holds — reached the leaf writer and was refused in the VM's words, "attempt to compare number
		<= nil", with no field and no fix (M6 audit REPL-11). And the leaf writers were built with no
		path, so a datatype refused in a replicated value was "this value" wherever it sat (found in
		M6 phase 1). A `vector2` is read as `.X` and `.Y`, so a table stands in for one under lune.
	]]
	local posed = Delta.build(
		Ir.lower(t.struct({ n = t.u8, e = t.struct({ a = t.u8 }), pose = t.struct({ at = t.vector2 }) }))
	)
	local held = { n = 1, e = { a = 2 }, pose = { at = { X = 1, Y = 1 } } }

	local function refusal(base: any, value: any): string
		Buffer.load(nil)

		local ok, why = pcall(posed.write, base, value)

		Buffer.take()
		return if ok then "(written)" else tostring(why)
	end

	local cleared = refusal(held, { n = nil, e = { a = 2 }, pose = held.pose })

	check(
		"a required field set to nil in a patch is refused naming it",
		string.find(cleared, '[netweave] field "n" is missing', 1, true) ~= nil
	)
	check("and not in the VM's words", string.find(cleared, "attempt to", 1, true) == nil)
	check(
		"one level down, by its path",
		string.find(
			refusal(held, { n = 1, e = {}, pose = held.pose }),
			'[netweave] field "e.a" is missing',
			1,
			true
		) ~= nil
	)

	local bent = { n = 1, e = { a = 2 }, pose = { at = { X = 0 / 0, Y = 0 } } }

	check(
		"a datatype refused in a patch is named by its path",
		string.find(refusal(held, bent), 'field "pose.at"', 1, true) ~= nil
	)
	check("and against nothing", string.find(refusal(nil, bent), 'field "pose.at"', 1, true) ~= nil)

	Buffer.load(nil)

	suite.passing()
end

do
	--[[
		**A patch against a baseline that is not there is refused.**

		The bits at the front of a patch say which fields it carries; the rest are "unchanged", which
		is only readable against a value that has them. Merging one into nothing produced a struct
		with fields missing — a value the channel's own `codec.check` refuses, handed to a handler
		that was promised it could not be.

		Nobody has to be attacking for it to happen: a client that refuses one change holds a
		baseline the server has already moved past, and the next honest patch is computed against
		something it no longer has. `PLAN-M4` phase 6 found it with the fuzzer, 8 times in 4,000
		mutated rounds, and the recovery it needs — refuse, then ask for the channel again — was
		already built.
	]]
	local schema = t.struct({ hp = t.u8, gold = t.u16 })
	local delta = Delta.build(Ir.lower(schema))

	local held = { hp = 5, gold = 10 }

	suite.failing()

	Buffer.take()
	Buffer.load(nil)
	check("one field moving is a patch", delta.write(held, { hp = 6, gold = 10 }))

	local packed = Buffer.take()

	Buffer.beginRead(packed, nil)
	local value, failure = delta.apply(nil)

	equals("and against no baseline it is nothing", value, nil)
	check("with a reason, which is what separates it from a removal", failure ~= nil)

	--[[ The same bytes against the baseline they were written for. Without this the assertion above
	     would hold for a `Delta` that refused every patch ever written. ]]
	Buffer.beginRead(packed, nil)
	local merged, refused = delta.apply(held)

	equals("the same patch against the baseline it was written for merges", refused, nil)
	check("into the value it describes", deepEquals(merged, { hp = 6, gold = 10 }))

	--[[ A nested struct the patch did not touch is the same hole one level down, and it is a
	     separate branch of the merger — the one that recurses rather than reading a value. ]]
	local nested = Delta.build(Ir.lower(t.struct({ n = t.u8, pos = t.struct({ x = t.u8, y = t.u8 }) })))

	Buffer.load(nil)
	nested.write({ n = 1, pos = { x = 1, y = 2 } }, { n = 2, pos = { x = 1, y = 2 } })

	local partial = Buffer.take()
	Buffer.beginRead(partial, nil)

	local _, missing = nested.apply(nil)
	check("a sub-struct nothing carried is refused too", missing ~= nil)

	Buffer.load(nil)
end

suite.passing()

do
	--[[
		**A baseline that is there and is falsy is a baseline.**

		The refusal above asks `base == nil` of each field the patch did not carry, and the only
		baseline it was ever asked about held 5 and 10. `not base` is the same test for those and a
		different one for a boolean field that is `false`: the field is present, the patch says it
		did not move, and the merger refuses the patch as having nothing to fall back on. The client
		then gives the channel up and asks for all of it again — on every change to any *other*
		field, for as long as that one stays `false`. Nothing is wrong on arrival, because the
		resync delivers the right value; what it costs is a full snapshot per patch. `0` is the same
		field for a build that treats it as absent, which is how the issue met it (issue #14).

		Success-path, and tagged so: an honest patch against the baseline it was written for.
	]]
	local schema = t.struct({ alive = t.boolean, hp = t.u8, gold = t.u16 })
	local delta = Delta.build(Ir.lower(schema))

	local held = { alive = false, hp = 0, gold = 10 }

	Buffer.take()
	Buffer.load(nil)
	check("one field moving beside a false and a 0", delta.write(held, { alive = false, hp = 0, gold = 11 }))

	local packed = Buffer.take()

	equals("carries the one field and not the two that stayed", buffer.len(packed), 3)

	Buffer.beginRead(packed, nil)
	local merged, refused = delta.apply(held)

	equals("the patch is not refused for want of a baseline", refused, nil)
	check("and merges into the value it describes", deepEquals(merged, { alive = false, hp = 0, gold = 11 }))
	check("with false still false rather than absent", merged ~= nil and merged.alive == false)
	check("and 0 still 0", merged ~= nil and merged.hp == 0)

	--[[ One at a time as well, so a failure names which of the two it was. ]]
	local flag = Delta.build(Ir.lower(t.struct({ alive = t.boolean, gold = t.u16 })))

	Buffer.load(nil)
	flag.write({ alive = false, gold = 1 }, { alive = false, gold = 2 })

	local overFlag = Buffer.take()
	Buffer.beginRead(overFlag, nil)

	local _, overFalse = flag.apply({ alive = false, gold = 1 })
	equals("a patch over a baseline of false merges", overFalse, nil)

	local zero = Delta.build(Ir.lower(t.struct({ hp = t.u8, gold = t.u16 })))

	Buffer.load(nil)
	zero.write({ hp = 0, gold = 1 }, { hp = 0, gold = 2 })

	local overNumber = Buffer.take()
	Buffer.beginRead(overNumber, nil)

	local _, overZero = zero.apply({ hp = 0, gold = 1 })
	equals("and so does one over a baseline of 0", overZero, nil)

	--[[
		The other side of the same line, which is a refusal and is tagged as one: the same two
		patches over a baseline that does not hold the field **at all**. `false` and `0` are values;
		a missing key is the hole. Without these the four merges above would hold for a merger that
		had stopped refusing anything — and it is a different path from `apply(nil)` above, where
		the whole struct is absent rather than one field of it.
	]]
	suite.failing()

	Buffer.beginRead(overFlag, nil)
	local holed, noFlag = flag.apply({ gold = 1 })

	equals("the same patch over a baseline with no boolean there is nothing", holed, nil)
	check("and is refused, because absent is not false", noFlag ~= nil)

	Buffer.beginRead(overNumber, nil)
	local short, noNumber = zero.apply({ gold = 1 })

	equals("and over a baseline with no number there", short, nil)
	check("refused too, because absent is not 0", noNumber ~= nil)

	suite.passing()

	Buffer.load(nil)
end

-- ---------------------------------------------------------------------------------------------
-- What "the same" means for a union
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The property above shows a changed union arrives. What it cannot show is the other half: that
		an **unchanged** one writes nothing, which is the whole economy of a patch and the one thing a
		diff can get wrong while still round-tripping perfectly.

		A union needs its own comparison because two branches share no fields: comparing them the way
		a struct is compared would read `value.x` off a branch that has no `x`, find nil on both
		sides, and call two different actions the same.
	]]
	local delta = Delta.build(Ir.lower(t.struct({
		n = t.u8,
		act = t.union({ move = t.struct({ x = t.u8, y = t.u8 }), wait = t.u8 }),
	})))

	local base = { n = 1, act = { tag = "move", value = { x = 1, y = 2 } } }

	Buffer.take()
	Buffer.load(nil)

	check("an equal union writes nothing", not delta.write(base, {
		n = 1,
		act = { tag = "move", value = { x = 1, y = 2 } },
	}))

	Buffer.load(nil)
	check(
		"a value inside the same branch is a change",
		delta.write(base, {
			n = 1,
			act = { tag = "move", value = { x = 9, y = 2 } },
		})
	)

	Buffer.load(nil)

	--[[ The case a struct-shaped comparison gets wrong: `wait` has no `x` or `y`, so a walk over the
	     move branch's field names finds nil on both sides and concludes nothing moved. ]]
	check(
		"and so is the same value in another branch",
		delta.write(base, {
			n = 1,
			act = { tag = "wait", value = 1 },
		})
	)

	Buffer.load(nil)

	--[[
		**The bit fork, pinned by an assertion rather than by a require-time self-check.** A union's
		branches share their flag bits — only one branch is ever present — so its scope is the tag
		plus the *widest* branch, not the sum. `Ir.luau` asserts that at require time, which means
		the mutation is caught by the module failing to load rather than by a test; M4-1 counted it
		among the pins that are not tests. Three flags in one branch, one in the other, one tag bit:
		four, where a summed layout says five.
	]]
	local forked = Ir.lower(t.struct({
		act = t.union({
			a = t.struct({ p = t.boolean, q = t.boolean, r = t.boolean }),
			b = t.boolean,
		}),
	}))

	equals("a union's scope is the tag plus the widest branch", (forked.scope :: any).bits, 4)
end

-- ---------------------------------------------------------------------------------------------
-- Everything a node is, carried into the layout derived from it
-- ---------------------------------------------------------------------------------------------

do
	--[[
		**The one hand-kept list nothing was testing.**

		`Ir.patch` derives a second layout from the state one, and everything that is not a struct is
		copied whole by `cloneNode`. That copy was field by field, so a property added to `Node` and
		not added there produced a patch layout that reads a *different value* than the state layout
		wrote — no compile error, no failed round trip on the state side, and a silently wrong number
		on the client.

		M4 phase 8 added four properties (`step`, `whole`, `utf8`, `pattern`) and the copy carried
		none of them. A `t.quantized` field inside `nw.replicate` lost its step on the patch side and
		was read as a raw count of levels: measured, `-0.5` sent and `-1` delivered — the count fell
		outside the declared range, so the reader refused it and handed back the minimum.

		The copy is `table.clone` now, so a property comes across by default and only the four bit
		*positions* are dropped. What follows is the assertion that would have caught it — and it
		checks the layout rather than only the round trip, because a patch that is self-consistently
		wrong round-trips fine against itself.
	]]
	local schema = t.struct({
		normal = t.quantized(-1, 1, 2 / 254),
		owner = t.u53,
		name = t.string(1, 8, { utf8 = true, pattern = "%w+" }),
	})

	local state = Ir.lower(schema)
	local patch = Ir.patch(state)

	--[[ Down through the root's own optional, then each field's. ]]
	local fields = (patch.root.inner :: Ir.Node).fields :: { Ir.Field }
	local carried: { [string]: Ir.Node } = {}

	for _, field in fields do
		carried[field.name] = field.node.inner :: Ir.Node
	end

	--[[
		**A patch layout is always `counted`.** `Ir.patch` copied `lower`'s rule — static when the
		size is fixed — which is wrong for a reason `lower` cannot know: the same channel emits a
		removal, which is the flag bytes and nothing else, and a change carrying values, so where a
		refused one ends is not knowable from the schema. `Channel.make` hardcoded `"counted"` beside
		it, so nothing read this and nothing broke; the next reader of `delta.layout.framing` would
		have got an answer the wire format contradicts (M4 report finding 42).
	]]
	equals("a patch is counted", patch.framing, "counted")

	--[[ The case that was wrong: a struct of nothing but flags is *statically* framed as state, and
	     its patch reported the same — one byte, no length. ]]
	local flags = Ir.lower(t.struct({ a = t.boolean, b = t.enum({ x = true, y = true }) }))
	local flagPatch = Ir.patch(flags)

	equals("a struct of flags is static as state", flags.framing, "static")
	equals("and counted as a patch", flagPatch.framing, "counted")
	check("even though its size is fixed", flagPatch.fixedSize ~= nil)

	equals("a quantised field keeps its step through the derivation", carried.normal.step, 2 / 254)
	equals("and its offset", carried.normal.offset, -1)
	check("a u53 keeps its wholeness", carried.owner.whole == true)
	check("a string keeps its utf8 flag", carried.name.utf8 == true)
	equals("and its pattern", carried.name.pattern, "%w+")

	--[[ And end to end, because a property that reaches the node and is then not read is the same
	     defect one layer down. ]]
	local delta = Delta.build(state)

	Buffer.take()
	Buffer.load(nil)

	local base = { normal = 0, owner = 1, name = "a" }
	local next_ = { normal = -0.5, owner = 7594110182, name = "abc" }

	check("the patch was written", delta.write(base, next_))

	local packed = Buffer.take()
	Buffer.beginRead(packed, nil)

	local merged, refused = delta.apply(base)

	equals("and read back", refused, nil)
	check(
		`the quantised field is a value and not a count of levels: {tostring(merged.normal)}`,
		math.abs(merged.normal - -0.5) <= (2 / 254) / 2
	)
	equals("the wide integer survives", merged.owner, 7594110182)
	equals("and the constrained string", merged.name, "abc")

	Buffer.load(nil)
end

suite.finish()

return true
