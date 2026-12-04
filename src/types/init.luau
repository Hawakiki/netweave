--!strict
--!optimize 2

--[=[
	@class Types

	The type vocabulary. One declaration yields the payload type, the validation, and the
	serialisation — you never write a schema and a type guard that can drift apart.

	```lua
	local t = require(Packages.netweave.types)

	local Shot = t.struct({
		origin = t.vector3,
		direction = t.unitVector3,
		seq = t.u16,
	})
	-- Shot : Type<{ origin: Vector3, direction: Vector3, seq: number }>
	```

	:::caution
	**The type names live on the module, not on `nw.types`.** ~~`local t =
	require(Packages.netweave).types`~~ — and `local t = nw.types` — bind the *value*: the same
	constructors, and no `t.PayloadOf`, `t.Type` or `t.InstanceOptions`, because a table field
	cannot carry a type namespace. Written that way, `type Shot = t.PayloadOf<typeof(Shot)>` is
	`Unknown type 't.PayloadOf'` (M6 audit, `M6-50`: this docstring prescribed it). Require this
	module itself where the names are needed; the constructors are identical either way.
	:::

	Constraints live inside the type rather than beside it. `t.f32(-90, 90)` is a pitch, and the
	codec derives both the range check and a narrower encoding from that one expression.

	:::caution
	Payload inference needs Luau's new type solver. Without it the library still loads and runs,
	but nothing here is checked. See `docs/DESIGN-API.md` §7.
	:::
]=]

--[[
	A type is inert. It computes nothing and encodes nothing; the codec lowers it to an IR and runs
	the layout passes over that (`PLAN-M1` D-1). Keeping it inert is what creates the layout window
	at all — ByteNet builds closures straight from the schema and so can never see two fields at
	once (`RESEARCH §3.8-N`).
]]

--[=[
	@type Encoding "u8" | "u16" | "u32" | "u53" | "i8" | "i16" | "i32" | "i53" | "f32" | "f64"
	@within Types

	Storage width for a number, and the component width of a vector.

	This is an upper bound, not a promise: a range narrower than the encoding lets the codec store
	fewer bytes and subtract the minimum, so `t.u16(1000, 1255)` occupies one byte on the wire.
]=]
export type Encoding = "u8" | "u16" | "u32" | "u53" | "i8" | "i16" | "i32" | "i53" | "f32" | "f64"

--[=[
	@type Kind "boolean" | "number" | "string" | "buffer" | "vector2" | "vector3" | "cframe" | "color3" | "instance" | "enum" | "literal" | "optional" | "array" | "map" | "struct" | "union"
	@within Types

	What a descriptor describes. The codec dispatches on this.
]=]
export type Kind =
	"boolean"
	| "number"
	| "string"
	| "buffer"
	| "vector2"
	| "vector3"
	| "cframe"
	| "color3"
	| "instance"
	| "enum"
	| "literal"
	| "optional"
	| "array"
	| "map"
	| "struct"
	| "union"

--[=[
	@interface Descriptor
	@within Types
	.kind Kind
	.encoding Encoding? -- numbers, and vector components
	.min number? -- value range for numbers, length range for strings, buffers and arrays, entry count range for maps
	.max number?
	.step number? -- `quantized`: the size of one wire level
	.utf8 boolean? -- `string`: the bytes must decode as UTF-8
	.pattern string? -- `string`: a Lua pattern the whole value must match
	.class string? -- `instance`: the class an arrival must be, or nil for any
	.descendantOf Instance? -- `instance`: the container an arrival must be inside
	.variants { string }? -- `enum`: variant names, sorted. Wire index is the position here
	.literal (string | boolean | number)? -- `literal`: the one value, which costs nothing on the wire
	.default (string | boolean | number)? -- `optional`: what an absent value reads as, and what is not sent
	.unit boolean? -- `vector3`: the magnitude must be 1
	.inner Descriptor? -- `optional`
	.element Descriptor? -- `array`
	.key Descriptor? -- `map`
	.value Descriptor? -- `map`
	.fields { [string]: Descriptor }? -- `struct`
	.branches { [string]: Descriptor }? -- `union`: branch name to schema
	.order { string }? -- `struct`: field names, sorted. Wire order is the order here

	An untyped type. Most fields are unused by most kinds; the codec reads only the ones its
	`kind` implies.
]=]
export type Descriptor = {
	kind: Kind,
	encoding: Encoding?,
	min: number?,
	max: number?,
	step: number?,
	class: string?,
	descendantOf: Instance?,
	utf8: boolean?,
	pattern: string?,
	variants: { string }?,
	literal: (string | boolean | number)?,
	default: (string | boolean | number)?,
	unit: boolean?,
	inner: Descriptor?,
	element: Descriptor?,
	key: Descriptor?,
	value: Descriptor?,
	fields: { [string]: Descriptor }?,
	branches: { [string]: Descriptor }?,
	order: { string }?,
}

--[=[
	@type Type<T> Descriptor & { __payload: T }
	@within Types

	A descriptor carrying the payload type it decodes to. `__payload` is a phantom: never assigned
	at runtime, never read at runtime, present so a `type function` can pull `T` back out.
]=]
--[[
	`Descriptor` and `Type<T>` duplicate their fields on purpose, and must stay in sync.

	Luau refuses a recursive type instantiated at different parameters, so `Type<T>` cannot both be
	generic and refer to itself for its children. Expressing it as `Descriptor & { __payload: T }`
	does compile, but breaks two things verified working in `spike/inference/`: a metatable-wrapped
	table stops being a subtype of the intersection, so `t.u8` is no longer usable where a
	`Type<number>` is expected; and `readproperty` inside a `type function` can no longer see
	through it, so `t.struct` stops inferring. A flat duplicate keeps both.

	`tests/types_ok.luau` asserts the two stay structurally compatible, so drift is a build break
	rather than a surprise.
]]
export type Type<T> = {
	kind: Kind,
	encoding: Encoding?,
	min: number?,
	max: number?,
	step: number?,
	class: string?,
	descendantOf: Instance?,
	utf8: boolean?,
	pattern: string?,
	variants: { string }?,
	literal: (string | boolean | number)?,
	default: (string | boolean | number)?,
	unit: boolean?,
	inner: Descriptor?,
	element: Descriptor?,
	key: Descriptor?,
	value: Descriptor?,
	fields: { [string]: Descriptor }?,
	branches: { [string]: Descriptor }?,
	order: { string }?,
	__payload: T,
}

--[[
	Does: evaluated by the analyzer, never called at runtime. Given the type of a schema value, it
	      answers the table type that carries `__payload`: the type itself when it is not an
	      intersection, the first table component with a `__payload` property when it is — which
	      is what `t.u8`, `t.string`, `t.vector3` and `t.instance` are. An intersection with no
	      such component is answered unchanged
	Effects: none; it builds no type and reports nothing
	On error: none. A type that is not a schema is passed through, for the caller's own shape
	          test to refuse in the caller's own words
	Requires: Luau's new type solver, which is the only one that evaluates a `type function`.
	          Every type function that reads `__payload` calls this first

	A callable type's table half.

	`Ranged<T>`, `Text`, `Componented<T>` and `Classed` are `Type<T> & ((…) -> Type<T>)`: an
	intersection, because that is the only spelling that checks the **types** of the arguments and
	still lets the value be used bare. A `typeof(setmetatable(…))` alias enforced the argument count
	alone, so `t.u8(0, "b")` and `t.instance(5)` were accepted and the wrong storage was declared
	(M4-1; `PLAN-M5` D-1).

	The cost is this function. To a `type function` an intersection is not a table, so
	`readproperty("__payload")` on one answers nothing — every payload extraction below has to take
	the table half out first. Private, because nothing outside needs the shape; the two other
	modules that read a schema's payload carry their own copy, since a `type function` cannot
	reference an outer local and calling across a `require` needs the name exported.
]]
-- selene: allow(undefined_variable)
type function carrierOf(ty: type): type
	if not ty:is("intersection") then
		return ty
	end

	for _, part in ty:components() do
		if part:is("table") and part:readproperty(types.singleton("__payload")) then
			return part
		end
	end

	return ty
end

--[=[
	@type PayloadOf<T> T
	@within Types

	@error "PayloadOf takes a netweave type and extracts what it carries" -- the argument is not a table type with a `__payload` property

	Extracts the payload type out of a `Type<T>`.

	```lua
	local t = require(Packages.netweave.types) -- the module: `nw.types` is a value and has no types

	local ShotType = t.struct({ origin = t.vector3, seq = t.u16 })
	type Shot = t.PayloadOf<typeof(ShotType)> -- { origin: Vector3, seq: number }
	```

	:::caution
	A `type function`: the analyzer evaluates it and nothing runs in the game. The error above is
	a type error, printed word for word at the line that names the type, and only under Luau's new
	type solver. Without that solver the alias is not evaluated and nothing annotated with it is
	checked.
	:::
]=]
-- selene: allow(undefined_variable)
export type function PayloadOf(ty)
	ty = carrierOf(ty)

	--[[ Asked before `readproperty`, which raises its own message on a non-table — `type.readproperty:
	     expected self to be either a table, but got number instead` — printed verbatim at the call
	     site in a game's declaration file, where nothing about it names netweave or the fix. ]]
	local advice = "PayloadOf takes a netweave type and extracts what it carries: "
		.. "t.PayloadOf<typeof(ShotType)>, where ShotType came from t.struct, t.u8 or t.array. "
		.. "A payload type is what comes out of it, not what goes in."

	if not ty:is("table") then
		error(advice)
	end

	local payload = ty:readproperty(types.singleton("__payload"))

	if not payload then
		error(advice)
	end

	return payload
end

--[[
	**The Q5 instantiation, which this type function needed and did not have.**

	`spike/declare/README.md` Q5, measured again by M4's security report: an `export type function`
	that its own module never references does not reduce for a module that requires it. It becomes an
	error type — silently — so `type Shot = t.PayloadOf<typeof(ShotType)>` named nothing, and
	`local wrong: Shot = { origin = "no" }` compiled. Every game function annotated with the alias
	the docstring above prescribes was unchecked.

	`StructPayload` and `EnumPayload` never had the problem because `t.struct` and `t.enum` name them
	in their own signatures. `PayloadOf` is the one nothing else in this file mentions, and one
	reference is enough. `Trust.luau` carries the same two lines for the same reason.
]]
type _instantiatePayloadOf = PayloadOf<Type<{ probe: boolean }>>

--[[
	**The two-parameter seam, and the one-parameter one behind it.**

	`t.map<K, V>(key: Type<K>, value: Type<V>)` compiled for primitives and failed for the schema
	every replicated-entities game writes first: `t.map(t.u16, Entity)` was `Expected this to be
	exactly 'unknown', but got '{ hp: number }'`, because the solver does not unify a generic
	parameter against a type-function result — `Entity` is a `Type<StructPayload<…>>`, and a `T`
	read out of that is `unknown`, not the struct (M4-1, 중대). Measured next: `t.optional(Entity)`
	and `t.array(Entity)` had the same seam outside a spec literal, so `nw.validate(t.optional(S),
	v)` returned an unbranded `unknown?` and the brand never applied on that path.

	Reading `__payload` directly is what `t.struct` has always done and what works. Three small
	type functions, one per constructor, each with its own message, rather than `PayloadOf` reused,
	because the message prints verbatim at the call site and has to name the constructor that was
	called. The extraction is spelled out three times because a type function cannot reference an
	outer local — the analyzer refuses it as a syntax error.
]]

--[=[
	@type OptionalPayload<I, D> I? | I
	@within Types

	@error "t.optional takes a netweave type, as in t.optional(t.u16) or t.optional(Entity)" -- the inner argument's type carries no `__payload`
	@error "t.optional cannot wrap an optional" -- the inner type's payload may already be nil
	@error "t.optional takes a default only for a number, a string, a boolean or an enum" -- a default was given and the payload is none of those
	@error "t.optional was given a default of the wrong kind" -- the default's primitive kind is not the payload's

	What [Types.optional] carries: the inner type's payload, or nil — and with a default, the
	payload alone, because an absent value reads as the default. Applied for you.

	:::caution
	Evaluated by the analyzer at each `t.optional(...)` call; the errors are type errors at that
	line, and nothing here runs in the game. An inner type of `any` — a schema built at runtime —
	answers `any` with no error. The runtime checks of the same default are [Types.optional]'s
	own, and they are stricter: this compares kinds only, not ranges, variants, lengths or what a
	string may contain — a number or a string is a value to the game and a `number` or a `string`
	to the analyzer. An inner optional that carries a default is not seen here either, because its
	payload is never nil.
	:::
]=]
--[[ A schema built at runtime reaches these through `any`, and `any` carries no `__payload`. It
     stays `any` on the way out rather than being refused: the analyzer has been bypassed on
     purpose, and the runtime `check()` is the guard on that path. ]]
-- selene: allow(undefined_variable)
export type function OptionalPayload(inner: type, default: type)
	if inner:is("any") then
		return types.any
	end

	inner = carrierOf(inner)

	local advice = "t.optional takes a netweave type, as in t.optional(t.u16) or t.optional(Entity). "
		.. "What was passed carries no payload, so it did not come from t.u8, t.struct, t.enum or "
		.. "another constructor"

	if not inner:is("table") then
		error(advice)
	end

	local payload = inner:readproperty(types.singleton("__payload"))

	if not payload then
		error(advice)
	end

	--[[ The runtime's own refusal, where the type can see it: only `t.optional` gives a payload
	     that may be nil (M6 audit, `M6-37`). ]]
	if (payload :: type):is("union") then
		for _, part in (payload :: type):components() do
			if part:is("nil") then
				error(
					"t.optional cannot wrap an optional: the inner type is already one, and one "
						.. "presence bit says everything two could. Write t.optional(T) once."
				)
			end
		end
	end

	--[[ An absent second argument arrives as `unknown` (measured, `spike/additions`), and nil is
	     the spelling of "no default" a caller could write out. ]]
	if default:is("unknown") or default:is("nil") then
		return types.unionof(payload :: type, types.singleton(nil))
	end

	--[[ The default's tag against the payload's, for the primitives the runtime admits: a string
	     default on a number field is a diagnostic here rather than a raise at the declaration. A
	     singleton's tag is "singleton", so its value's kind is read through it. ]]
	local function primitive(ty: type): string?
		if ty:is("singleton") then
			return type(ty:value())
		end

		if ty:is("number") or ty:is("string") or ty:is("boolean") then
			return ty.tag
		end

		if ty:is("union") then
			local kind: string? = nil

			for _, component in ty:components() do
				local each = primitive(component)

				if each == nil or (kind ~= nil and each ~= kind) then
					return nil
				end

				kind = each
			end

			return kind
		end

		return nil
	end

	local wanted = primitive(payload :: type)
	local given = primitive(default)

	if wanted == nil then
		error(
			"t.optional takes a default only for a number, a string, a boolean or an enum: those are the "
				.. "values two peers can compare, and a table default would be a fresh table on every read"
		)
	end

	if given ~= wanted then
		error(
			`t.optional was given a default of the wrong kind: this field carries a {wanted}, and the `
				.. `default is a {given or default.tag}`
		)
	end

	return payload :: type
end

--[=[
	@type ArrayPayload<E> { E }
	@within Types

	@error "t.array takes a netweave element type, as in t.array(t.u8) or t.array(Entity, 100)" -- the element's type carries no `__payload`

	What [Types.array] carries: a list of the element type's payload. Applied for you.

	:::caution
	Evaluated by the analyzer at each `t.array(...)` call; the error is a type error at that line.
	An element of type `any` answers `{ any }` with no error.
	:::
]=]
-- selene: allow(undefined_variable)
export type function ArrayPayload(element: type)
	if element:is("any") then
		return types.newtable(nil, { index = types.number, readresult = types.any, writeresult = types.any })
	end

	element = carrierOf(element)

	local advice = "t.array takes a netweave element type, as in t.array(t.u8) or t.array(Entity, 100). "
		.. "What was passed carries no payload, so it did not come from t.u8, t.struct, t.enum or "
		.. "another constructor"

	if not element:is("table") then
		error(advice)
	end

	local payload = element:readproperty(types.singleton("__payload"))

	if not payload then
		error(advice)
	end

	return types.newtable(
		nil,
		{ index = types.number, readresult = payload :: type, writeresult = payload :: type }
	)
end

--[=[
	@type MapPayload<K, V> { [K]: V }
	@within Types

	@error "t.map takes two netweave types, a key and a value, as in t.map(t.u16, Entity)" -- the key's or the value's type carries no `__payload`
	@error "a map key is …, and a map key has to be something the receiver can look it up by" -- the key's payload is a table, a buffer, or may be nil; "a set of …" when the value is literal `true`

	What [Types.map] carries: the key type's payload indexing the value type's. Applied for you.

	:::caution
	Evaluated by the analyzer at each `t.map(...)` and `t.set(...)` call; the errors are type
	errors at that line. A key or a value of type `any` contributes `any` with no error. ~~Which
	kinds may be a key is not asked here~~ A key that decodes to a table, to a buffer, or to nil
	is refused here as well as by [Types.map] at runtime; a `t.literal` key and a Roblox datatype
	key are refused only there, because a literal's payload is an enum's and a type function
	cannot tell a `Vector3` from an `Instance`.
	:::
]=]
-- selene: allow(undefined_variable)
export type function MapPayload(key, value)
	local advice = "t.map takes two netweave types, a key and a value, as in t.map(t.u16, Entity). "
		.. "One of them carries no payload, so it did not come from t.u16, t.string, t.struct or "
		.. "another constructor"

	local function payloadOf(carrier: type): type
		if carrier:is("any") then
			return types.any
		end

		carrier = carrierOf(carrier)

		if not carrier:is("table") then
			error(advice)
		end

		local payload = carrier:readproperty(types.singleton("__payload"))

		if not payload then
			error(advice)
		end

		return payload
	end

	local index = payloadOf(key)
	local payload = payloadOf(value)

	--[[ What `MAP_KEYS` refuses at runtime, for the kinds whose payload gives them away (M6 audit,
	     `M6-37`): the payload is asked because the kind cannot be — `kind` is typed as the whole
	     `Kind` union. A set is a map to literal `true`, so the words follow the value. ]]
	local function fresh(ty: type): string?
		if ty:is("nil") then
			return "an optional, which is nil when absent, and nil cannot be a key at all"
		end

		if ty:is("table") then
			return "a struct, an array, a map or a union, which decodes to a fresh table on the other side"
		end

		if ty:is("buffer") then
			return "a buffer, which decodes to a fresh buffer on the other side"
		end

		if ty:is("union") then
			for _, part in ty:components() do
				local why = fresh(part)

				if why then
					return why
				end
			end
		end

		return nil
	end

	local why = fresh(index)

	if why then
		local set = payload:is("singleton") and payload:value() == true

		error(
			(
				if set
					then "a set of this element cannot be looked up on the other side: it is "
					else "a map key is "
			)
				.. why
				.. (if set
					then ". "
					else ", and a map key has to be something the receiver can look it up by. ")
				.. "Use t.u16, t.string(0, 32), t.boolean, an enum or t.instance, and put the rest of "
				.. "the value in a map keyed by it."
		)
	end

	return types.newtable(nil, { index = index, readresult = payload, writeresult = payload })
end

--[=[
	@type StructPayload<F> F
	@within Types

	@error "struct field \"name\" is not a netweave type" -- a field's type is not a table type with a `__payload` property
	@error "a struct field is named by a string key" -- the table is a list, or has a numbered entry among its fields
	@error "a struct needs at least one field" -- the table type has no fields

	Maps a table of types to a table of their payloads. This is what lets [Types.struct] infer its
	own result.

	Rarely written by hand — `t.struct` applies it for you.

	:::caution
	Evaluated by the analyzer at each `t.struct(...)` call; the errors are type errors at that
	line. ~~Unlike the optional, array and map forms it has no pass for `any`~~ A field of type
	`any` — a schema built at runtime — contributes `any` with no error, as it does in the
	optional, array and map forms, and a field written `= nil` is no field, as it is none at
	runtime (M6 audit, `M6-37`: both were refused here and accepted there).
	:::
]=]
--[[
	Luau has no mapped types, so without this a heterogeneous struct cannot even be expressed: the
	naive `struct<V>(fields: { [string]: Type<V> })` signature unifies `V` across fields and
	rejects `{ id = t.u8, name = t.string }` outright (`spike/inference/README.md`, Q1 candidate A).
]]
-- selene: allow(undefined_variable)
export type function StructPayload(fields)
	local result = types.newtable()
	local count = 0

	--[[ A table with numbered entries is a list to the analyzer — an indexer, not properties — so
	     `t.struct({ [1] = t.u8 })` used to map nothing and pass (M6 audit, `M6-37`). The sentence
	     is the runtime's. A table indexed by string is a struct built where the analyzer cannot
	     see the names, and still passes with nothing mapped. ]]
	local indexer = if fields:is("table") then fields:indexer() else nil

	if indexer and indexer.index:is("number") then
		error(
			"a struct field is named by a string key, and this table has numbered entries. Write "
				.. "the fields as names — t.struct({ id = t.u8, name = t.string }) — or use t.array "
				.. "for a list."
		)
	end

	for key, property in fields:properties() do
		--[[ Through `carrierOf` before the shape test, not after: a callable constructor is an
		     intersection and `is("table")` is false for one, so the guard would refuse every
		     `t.u8` in a struct (`PLAN-M5` D-1). ]]
		local declared = property.read

		--[[ `b = nil` in a table literal is a property typed `nil`, and at runtime it is no key. ]]
		if declared and declared:is("nil") then
			continue
		end

		count += 1

		if declared and declared:is("any") then
			result:setproperty(key, types.any)
			continue
		end

		local field = if declared then carrierOf(declared) else nil
		local payload = if field and field:is("table")
			then field:readproperty(types.singleton("__payload"))
			else nil

		if not payload then
			error(
				'struct field "'
					.. tostring(key:value())
					.. '" is not a netweave type. Every field is one the type library built — '
					.. "t.u8, t.string(0, 32), t.optional(t.u16), another t.struct — because the "
					.. "field is serialised from it."
			)
		end

		result:setproperty(key, payload)
	end

	if count == 0 and not indexer then
		error("a struct needs at least one field: t.struct({ id = t.u8 }). An empty one carries nothing.")
	end

	return result
end

--[=[
	@type EnumPayload<V> V
	@within Types

	@error "an enum needs at least one variant" -- the table type passed to `t.enum` has no properties
	@error "an enum variant is named by a string key" -- the table is a list, or has a numbered entry
	@error "enum variant \"name\" must be set to true" -- a variant's value is not a boolean

	Turns a set of variant names into a union of string singletons. Applied by [Types.enum].

	:::caution
	Evaluated by the analyzer at each `t.enum(...)` call; the errors are type errors at that line.
	~~It reads the keys of the table's type and never the values~~ A value that is not a boolean
	is refused here; `{ a = false }` is still a variant to the analyzer — `true` and `false` are
	both `boolean` in a table literal — and a raise at runtime ([Types.enum]).
	:::
]=]
--[[
	The variants have to be written as table *keys* because Luau widens `{"a", "b"}` to `{string}`,
	losing exactly the information this exists to preserve.
]]
--[=[
	@type UnionPayload<B> B
	@within Types
	@error "union branch \"name\" is not a netweave type" -- a branch's type is not a table type with a `__payload` property
	@error "a union branch is named by a string key" -- the table is a list, or has a numbered entry among its branches
	@error "a union needs at least one branch" -- the table type passed to `t.union` has no properties

	Turns a table of branch schemas into a **discriminated union** of `{ tag, value }` pairs. Applied
	by [Types.union].

	`t.union({ move = M, attack = A })` carries
	`{ tag: "move", value: MovePayload } | { tag: "attack", value: AttackPayload }`, so
	`if action.tag == "move" then` narrows `action.value` to the move payload and nothing else.

	:::caution
	Evaluated by the analyzer at each `t.union(...)` call; the errors are type errors at that
	line. A branch of type `any` carries `any`, as a struct field does.
	:::
]=]
--[[
	The `tag`/`value` shape rather than `{ move: M? } | { attack: A? }`, and the reason is narrowing
	rather than taste. Luau narrows a union of tables on a **singleton property**, so comparing `tag`
	against a literal selects one component and its `value` with it. A union of tables distinguished
	by which optional field is present narrows on `if action.move then`, which leaves the other
	branches' fields readable as `nil` — the reader can still write `action.attack` and get no error,
	which is the whole failure the tag exists to prevent.
]]
-- selene: allow(undefined_variable)
export type function UnionPayload(branches)
	local result = nil

	--[[ The three things `StructPayload` asks, for the same three reasons. ]]
	local indexer = if branches:is("table") then branches:indexer() else nil

	if indexer and indexer.index:is("number") then
		error(
			"a union branch is named by a string key, and this table has numbered entries. Name "
				.. "each branch — t.union({ move = Move, attack = Attack }) — because the name is "
				.. "the tag a handler compares."
		)
	end

	for key, property in branches:properties() do
		local declared = property.read

		if declared and declared:is("nil") then
			continue
		end

		--[[ `carrierOf` first, for the reason `StructPayload` gives. ]]
		local branch = if declared and not declared:is("any") then carrierOf(declared) else nil
		local payload = if declared and declared:is("any")
			then types.any
			elseif branch and branch:is("table") then branch:readproperty(types.singleton("__payload"))
			else nil

		if not payload then
			error(
				'union branch "'
					.. tostring(key:value())
					.. '" is not a netweave type. Every branch is one the type library built — a '
					.. "t.struct, t.u8, t.literal(true) for a branch that carries only its name."
			)
		end

		local case = types.newtable()
		case:setproperty(types.singleton("tag"), key)
		case:setproperty(types.singleton("value"), payload)

		result = if result then types.unionof(result, case) else case
	end

	if not result then
		error("a union needs at least one branch")
	end

	return result
end

-- selene: allow(undefined_variable)
export type function EnumPayload(variants)
	local result = nil

	--[[ A list is an indexer and no properties, so it used to fall through to "needs at least one
	     variant" — true, and not the mistake (M6 audit, `M6-37`). ]]
	local indexer = if variants:is("table") then variants:indexer() else nil

	if indexer and indexer.index:is("number") then
		error(
			"an enum variant is named by a string key, and this table has numbered entries. Write "
				.. "the variants as keys set to true — t.enum({ primary = true, secondary = true }) "
				.. "— because a list of strings is a `{ string }` to Luau and the names are lost."
		)
	end

	for key, property in variants:properties() do
		local value = property.read

		--[[ What a table literal's `true` can be typed as: a boolean, the singleton, or `any`. ]]
		local set = value == nil
			or value:is("any")
			or value:is("boolean")
			or (value:is("singleton") and value:value() == true)

		if not set then
			error(
				'enum variant "'
					.. tostring(key:value())
					.. '" must be set to true: t.enum({ '
					.. tostring(key:value())
					.. " = true }). The names are the keys, and the value is only there to make them keys."
			)
		end

		result = if result then types.unionof(result, key) else key
	end

	if not result then
		error("an enum needs at least one variant")
	end

	return result
end

--[=[
	@type Ranged<T> Type<T>
	@within Types

	A type that is usable bare and callable to constrain it. Both forms appear in the same
	declaration:

	```lua
	seq = t.u16,           -- the encoding's full range
	slot = t.u8(0, 2),     -- narrowed, and stored in fewer bits
	```

	The pair means a **value** range for numbers and a **length** range for strings and buffers.

	:::caution
	The call raises, at the declaration, for a range it cannot honour — a bound that is not a
	number, a minimum above the maximum, a range outside the encoding's own, a fractional bound
	on anything but `t.f32` and `t.f64`, or a third argument — each as `[netweave] <name> …`.
	What it returns is a plain type: it is not callable a second time.
	:::
]=]
export type Ranged<T> = Type<T> & ((min: number, max: number) -> Type<T>)

--[=[
	@interface TextOptions
	@within Types
	.utf8 boolean? -- the bytes must decode as UTF-8
	.pattern string? -- a Lua pattern the whole value must match, anchored by netweave
	.charset string? -- a Lua character class every byte must belong to, written without the brackets

	What [Types.string] accepts after its length bounds.

	`charset` and `pattern` say the same kind of thing and cannot both be given. `charset = "%w_"`
	is stored as the pattern `[%w_]*`, so two peers declaring it either way agree; it exists
	because a class with one repetition is the one shape of pattern whose cost is linear in the
	value whatever the length, and a peer chooses the length.
]=]
export type TextOptions = {
	utf8: boolean?,
	pattern: string?,
	charset: string?,
}

--[=[
	@type Text Type<string>
	@within Types

	A string type: callable to bound the length, and to say what the bytes may contain.

	```lua
	t.string(1, 20)                                 -- a length, as before
	t.string(1, 20, { utf8 = true })                -- and valid UTF-8
	t.string(1, 20, { charset = "%w_" })            -- and only word characters, at any length
	t.string(1, 20, { pattern = "%a+%d?" })         -- or a shape, when a set is not enough
	```

	:::note
	A `pattern` is refused past what the matcher can afford, because the matcher backtracks and a
	peer chooses the bytes: every unbounded item (`*`, `+`, `-`) multiplies the cost by the
	maximum length and every optional one (`?`) doubles it, and 65,536 is the most a declaration
	may reach. A `charset` is one class and one repetition, so it is never refused for cost.
	:::

	:::caution
	The call raises, at the declaration, for the range mistakes [Types.Ranged] lists and for
	options it cannot honour, each as `[netweave] t.string …`: options that are not a table, an
	option other than `utf8`, `pattern` and `charset`, a value of the wrong type, `charset` and
	`pattern` together, an empty one, a charset that is not a character class, a pattern with its
	own `^` or `$` anchor, a pattern that is not well formed or uses a back-reference, and a
	pattern whose worst case costs more than the note above allows.
	:::
]=]
export type Text = Type<string> & ((min: number, max: number, options: TextOptions?) -> Type<string>)

--[=[
	@type Componented<T> Type<T>
	@within Types

	A vector type, callable with the schema its **components** are carried at.

	```lua
	t.vector3                                   -- three f32, twelve bytes
	t.vector3(t.i16(-2048, 2048))               -- three u16, six
	t.unitVector3(t.quantized(-1, 1, 2 / 254))  -- three u8, three
	```

	:::caution
	The call raises, at the declaration, as `[netweave] <name> …`: for a second argument, for a
	component that is not a number type, and — on `t.unitVector3` — for a component that holds
	only whole numbers or does not reach -1 and 1. What it returns is a plain type: it is not
	callable a second time.
	:::
]=]
export type Componented<T> = Type<T> & ((component: Type<number>) -> Type<T>)

--[=[
	@interface InstanceOptions
	@within Types
	.descendantOf Instance? -- the container an arrival must be inside

	What [Types.instance] accepts after its class name.
]=]
export type InstanceOptions = {
	descendantOf: Instance?,
}

--[=[
	@type Classed Type<Instance>
	@within Types

	An instance type, callable with a class name to restrict what may arrive — and with a container
	to restrict where it may have come from.

	```lua
	t.instance("Sound")
	t.instance("BasePart", { descendantOf = workspace })
	```

	:::caution
	The call raises, at the declaration, as `[netweave] …`: for a class that is not a string, for
	options that are not a table or hold a key other than `descendantOf`, for a `descendantOf`
	that is not an Instance, and for a third argument. The class name is not checked to be a
	real class, so a misspelt one is a type nothing can ever satisfy. The container is kept by
	reference for as long as the type is.
	:::
]=]
export type Classed = Type<Instance> & ((className: string, options: InstanceOptions?) -> Type<Instance>)

--[[
	~~`f32` is `-2^24..2^24` and `f64` is `-2^53..2^53`.~~ **Those were the spans in which each
	encoding represents every *integer* exactly, and using them as the value range refused ordinary
	numbers** (M4 report): bare `t.f32` refused `1e8`, bare `t.f64` refused `1e18`, and
	`t.f32(0, 1e9)` was refused at declaration — with a range the author never wrote appearing in the
	message.

	The cap did no layout work either. A float is never narrowed (`Ir.lowerNumber`: subtracting a
	lower bound from a float and storing it narrower changes which values are representable), so
	these two numbers only ever validated, and validated the wrong property. What a float range is
	for is the author's own claim about the value — `t.f32(-1, 1)` for a normal, `t.f32(-90, 90)` for
	a pitch — and the encoding's own limit is the largest finite value it can hold.

	So: the largest finite `f32` and the largest finite double. `inf` is outside both, which is the
	intent — it round-trips, but it is a value no schema means to declare, and NaN was already
	refused because it fails both comparisons.

	The precision this does *not* promise is now in the docstrings, where the finding says it should
	have been: `f32` carries about seven significant digits, so a number past 2^24 comes back rounded.
]]
local MAX_F32 = 3.4028234663852886e38
local MAX_F64 = 1.7976931348623157e308

local ENCODING_RANGE: { [string]: { min: number, max: number } } = {
	u8 = { min = 0, max = 255 },
	u16 = { min = 0, max = 65535 },
	u32 = { min = 0, max = 4294967295 },
	u53 = { min = 0, max = 2 ^ 53 },
	i8 = { min = -128, max = 127 },
	i16 = { min = -32768, max = 32767 },
	i32 = { min = -2147483648, max = 2147483647 },
	i53 = { min = -(2 ^ 53), max = 2 ^ 53 },
	f32 = { min = -MAX_F32, max = MAX_F32 },
	f64 = { min = -MAX_F64, max = MAX_F64 },
}

--[[ Which encodings carry a fraction. Everything else — every integer encoding, and the *lengths*
     `t.string` and `t.buffer` are ranged by — has to be given whole bounds. ]]
local FRACTIONAL: { [string]: boolean } = { f32 = true, f64 = true }

local MAX_LENGTH = 65535

--[[ This file's name as a stack frame reports it, which is how `check` tells its own frames from
     the game's. Asked of the chunk rather than written down, because the name is the host's: a
     path under lune, an Instance's full name in Roblox. ]]
local SELF = debug.info(1, "s")

--[[
	Does: the declaration-time assert of this file: does nothing when `condition` is true, and
	      raises `message` when it is false, at the line that called into this file
	Effects: none
	On error: raises `[netweave] <message>`, positioned at the nearest frame on the stack that is
	          neither this file's nor a C function's: the line a `t.` constructor was called on,
	          however many of this file's helpers stand between it and here, and for a
	          constructor passed to `pcall` the line of the `pcall`. A message with no position
	          means there is no such frame. Never wire data: the arguments are a schema the game
	          wrote
	Requires: none. `message` is built by the caller before the call, whether or not it is needed

	Declaring a schema is programmer territory, so it throws. Wire data never reaches here.

	~~`error(…, 3)`~~ **A fixed level names the right line only while the number of frames between
	here and the game is the number that was counted, and under `--!optimize 2` it is not** (M6
	audit, DOC-6). This function is small enough to be inlined into its caller, and then level 3
	is one frame further out than it reads. Measured under lune with a twelve-line copy of this
	shape: at `--!optimize 1` it names the declaration, at `--!optimize 2` the line that called
	the function the declaration is in. Here that was a bad range reporting no position at all at
	a module's top level, and inside a function the line that *called* that function — a wrong
	line presented as the right one. Called from a helper (`sortedKeys`, `refineText`,
	`checkDefault`) the same level happened to land. So the level is found, not counted: the first
	frame that is not this file is the declaration, whatever was inlined and however deep the
	helper is. The walk runs only on the way to a raise.
]]
local function check(condition: boolean, message: string)
	if not condition then
		local level = 1

		while true do
			local source = debug.info(level, "s")

			if source ~= SELF and source ~= "[C]" then
				break
			end

			level += 1
		end

		error(`[netweave] {message}`, level)
	end
end

--[[
	Returns `any` on purpose. The new solver does not push a call site's expected type into a
	generic return (`spike/inference/README.md`), so a `descriptor<T>` would infer `Type<unknown>`
	and every constructor would have to cast twice. Each public constructor states its own return
	type instead, which is where the type belongs to be read anyway.
]]
--[[
	Which tables this module built.

	`isType` was `type(value) == "table" and type(value.kind) == "string"`, so any table with a string
	`kind` passed `t.optional`, `t.array`, `t.map`, `t.struct`, `Channel`'s `requireType` and
	`nw.validate` — and every invariant the constructors enforce was advisory. Measured for five
	shapes (M4 report finding 7): `order = {"a","a"}` double-encodes, a `max` of 2^31 gives a 2 GB
	ceiling that the `maxBytes` policy is then measured against, `variants = {}` lowers to zero bits,
	and `nw.validate(bogus, 5)` minted a `Trusted`.

	A set rather than a field, because a field can be copied: `table.clone(t.u8)` would carry a
	sentinel across but is not in here. Weak keys, so a schema built inside a function is collectable
	with it, and the membership test is one lookup at declaration time — the wire path never asks.
]]
local constructed: { [any]: true } = setmetatable({}, { __mode = "k" }) :: any

--[[
	Does: turns a table of descriptor fields into a schema value: freezes it, records it as built
	      by this module, and returns the same table
	Effects: freezes `fields` in place — the caller's own table, not a copy — and adds it to the
	         module-level weak set `constructed`, which is what `t.isType` asks
	On error: none intended. `table.freeze` raises "table is already frozen" for one that is, and
	          every caller passes a table it has just made
	Requires: `fields` is a new table that nothing else will write to, already checked by the
	          constructor that built it. Nothing is validated here, and whatever is passed
	          becomes a value `t.isType` accepts
]]
local function descriptor(fields: { [string]: any }): any
	local frozen = table.freeze(fields)
	constructed[frozen] = true

	return frozen
end

--[[
	Does: records a callable constructor table as built by this module, and returns it unchanged
	Effects: adds `callable` to the module-level weak set `constructed`, so `t.isType` accepts it.
	         It does not freeze: the callers freeze before they call
	On error: none
	Requires: `callable` is a finished schema value. Nothing is validated here

	A callable constructor — `t.u8`, `t.string`, `t.vector3`, `t.instance` — is a `setmetatable`
	table rather than a `descriptor`, and is usable bare, so it is registered the same way.
]]
local function constructor(callable: any): any
	constructed[callable] = true

	return callable
end

--[[
	Does: returns the keys of `source` as a new list, sorted as strings. That order is the wire
	      order of a struct's fields, an enum's variants and a union's branches. `what` is the
	      word the message uses for a key ("struct field", "enum variant", "union branch")
	Effects: freezes the list it returns. `source` is not changed
	On error: raises through `check`: `[netweave] a <what> is named by a string key, and <key> is
	          a <type>…` for the first key that is not a string. Declaration time; never wire data
	Requires: `source` is a table; each caller checks that first

	Every key is checked to be a string before the sort. A number key reached `table.sort` and
	either sorted in silently — `t.enum({ [1] = true })` accepted with `variants = {1}` while the
	analyzer refused it for a different reason — or, mixed with strings, died in the VM's
	`attempt to compare string < number`, which names neither the constructor nor the key (M4-1).
]]
local function sortedKeys(source: { [string]: any }, what: string): { string }
	local keys = {}

	for key in source do
		check(
			type(key) == "string",
			`a {what} is named by a string key, and {tostring(key)} is a {typeof(key)}. Write `
				.. `\{ name = ... \}, not \{ ... \} — a list has positions where this needs names`
		)
		table.insert(keys, key)
	end

	table.sort(keys)
	return table.freeze(keys)
end

--[[
	Bare and callable share one descriptor, so `t.u8` and `t.u8(0, 10)` describe the same kind. The
	constrained form is a fresh frozen copy; nothing is mutated after definition.
]]
--[[
	What `t.string`'s third argument may say, checked at declaration rather than ignored.

	The report's own row for this asks for it because client strings reach `SetAsync` keys,
	`Instance.Name` and chat, where invalid UTF-8 or a control character surfaces as an error in game
	code with no packet to point at. A length bound cannot say any of that.

	`pattern` is anchored by netweave rather than by the author, so a pattern that already carries an
	anchor is refused: `"^" .. "^%w+$" .. "$"` matches a literal caret, and silently. Anchoring is the
	whole difference between "the name is word characters" and "the name contains a word character
	somewhere", and the unanchored reading is the one that lets anything through.
]]
local TEXT_OPTIONS: { [string]: boolean } = { utf8 = true, pattern = true, charset = true }
table.freeze(TEXT_OPTIONS)

--[[
	The matcher's worst case for a pattern with k unbounded items is about `max^k` steps, and this
	is the largest product `t.string` admits. 2^16 steps is 0.4 ms measured (`spike/pattern/cost`:
	two items at 256 bytes), which a `rate` can budget; the default `max` of 65,535 with two items
	is 4 × 10^9 steps, 25 seconds, which nothing can. So two unbounded items allow a `max` of 256,
	three allow 40, four allow 16, and one is linear at any length.

	~~`?` is bounded, so only `*`, `+` and `-` count.~~ **Struck through by the M6 audit (CODEC-3).**
	The product is over *every item the matcher can take two ways*, and an optional item is one:
	it is tried with its character and then without. Twenty-four `%w?` in a row over twenty-four
	bytes that fail at the last one is 2^24 attempts — 0.25 to 0.39 seconds for one packet, measured
	twice — and the rule above counted none of them, so k was 0 and any `max` passed. Its refusal
	even recommended the spelling. `patternSteps` is the product with both kinds in it.
]]
local PATTERN_STEPS = 65536

--[[ `LUA_MAXCAPTURES`, which Luau keeps at Lua's 32: the 33rd `(` the matcher reaches raises "too
     many captures" (measured under lune: 32 match, 33 raise, a position capture `()` counts). ]]
local MAX_CAPTURES = 32

--[[
	What `scanPattern` counted, which is everything the cost rule reads.

	`balanceUnbounded` and `balanceOptional` are the same two counts taken at the pattern's last
	`%b`, so they say how many ways the matcher can arrive there; both are nil when the pattern has
	none.
]]
type PatternShape = {
	unbounded: number,
	optional: number,
	balanceUnbounded: number?,
	balanceOptional: number?,
}

--[[ Frozen because every refused pattern gets this one table. The cast is for the solver: a
     frozen table's fields are read-only to it, and the type is written for the tables
     `scanPattern` fills in. ]]
local NO_SHAPE: PatternShape = table.freeze({ unbounded = 0, optional = 0 }) :: any

--[[
	Does: returns the most attempts the matcher can make with `unbounded` items that each take any
	      length up to `max` and `optional` items that each take one byte or none:
	      `max ^ unbounded * 2 ^ optional`, with `max` counted as 2 when it is less
	Effects: none
	On error: none. A product past what a double holds is `math.huge`, which compares as intended
	Requires: `max` is a length, zero or more; the two counts are whole and not negative

	An upper bound, not an estimate: each item is counted as if it could take every length whatever
	the others took, and the string has only `max` bytes to share between them. It is what
	`PATTERN_STEPS` was measured against, so the two stay comparable.

	An unbounded item over a value of one byte is an optional item — it takes that byte or it does
	not — so it counts as two ways and never fewer. Without that, `1 ^ k` is 1 for any k, and the
	rule would admit two hundred `a*` on a one-byte field: cheap, but Luau's matcher recurses once
	per item that matched and stops at 200 with a raise, which on the receive path is wire data
	reaching `error()` (measured under lune: "pattern too complex" at 250 items, none at 150).
	Sixteen items of either kind is the most this admits at any length.
]]
local function patternSteps(max: number, unbounded: number, optional: number): number
	return math.max(max, 2) ^ unbounded * 2 ^ optional
end

--[[
	Does: returns the longest value, in bytes, for which a pattern of this shape stays inside
	      `PATTERN_STEPS` — the number `t.string`'s refusal tells the author to lower the maximum
	      to — or nil when no length is short enough, because the optional items alone pass it
	Effects: none
	On error: none
	Requires: the counts are whole and not negative

	Solved from `patternSteps` rather than searched from 65,535 down, then walked to the exact
	boundary by multiplication: a root taken in floating point can land a hair under the whole
	number it should be, and a message that says 15 where 16 is accepted sends its reader to lower
	a maximum twice.
]]
local function affordableLength(unbounded: number, optional: number): number?
	if patternSteps(0, unbounded, optional) > PATTERN_STEPS then
		return nil
	end

	if unbounded == 0 then
		return MAX_LENGTH
	end

	local length = math.floor((PATTERN_STEPS / 2 ^ optional) ^ (1 / unbounded))

	while patternSteps(length + 1, unbounded, optional) <= PATTERN_STEPS do
		length += 1
	end

	while length > 0 and patternSteps(length, unbounded, optional) > PATTERN_STEPS do
		length -= 1
	end

	return math.min(length, MAX_LENGTH)
end

--[[
	Does: walks a Lua pattern by its grammar without running it, and returns two values: what is
	      wrong with it, or nil when it is well formed and inside the matcher's capture limit;
	      and its shape — how many unbounded items
	      it has (a single-character class followed by `*`, `+` or `-`), how many optional ones
	      (followed by `?`), and the same two counts as they stood at its last `%b`. The shape is
	      all zeroes whenever there is a problem
	Effects: none. The shape is a new table, or the shared frozen empty one for a problem
	On error: never raises; the problem is the first return value, a phrase the caller puts into
	          its own message. One value is not a phrase: the string "anchor", for a pattern
	          that starts with `^` or ends with an unescaped `$`, which the caller tests for by
	          equality
	Requires: `pattern` is a string. An empty one is reported as well formed, with no items

	What the declaration checks, because the matcher does not: Lua 5.3 §6.4.1 says a malformed
	pattern raises *during matching*, and the M4-1 report found the previous check — `string.find`
	against the empty string — reached nothing behind a literal. `"a%b"` was accepted at
	declaration and raised on the receive path, on a peer's string, outside `reject` (G4).

	So the pattern is walked here by the grammar in that section. Two things are refused that are
	well-formed: a back-reference (`%1`), because it needs a capture the walk would have to track
	and its cost is not the `max^k` bound below; and an anchor at either end, because netweave adds
	its own (see `TEXT_OPTIONS`). A `^` or `$` anywhere else is the literal character, as it is in
	Lua, and `%$` at the end is an escaped dollar, not an anchor — the old check read the last
	character alone and refused it.

	~~Returns the count of unbounded items — a single-character class followed by `*`, `+` or `-` —
	which is what the cost rule needs; `?` is bounded and `%b`/`%f` are linear.~~ **Two of those
	three were wrong** (M6 audit, CODEC-3, and what fixing it measured). An optional item is a
	choice the matcher makes twice, so it is counted. And `%b` is linear *each time it is
	reached*: it scans to the end of the value looking for its close, and behind an unbounded item
	it is reached once per length that item tried — `.-%b()` over 65,535 open brackets is two
	seconds (measured under lune), with one unbounded item, which the rule called linear at any
	length. So the counts are also taken at the last `%b`, where they are largest for one. `%f`
	looks at two bytes and is not counted.

	**The matcher has two limits of its own, and both raise** (M6 audit, CODEC-6). It holds
	`MAX_CAPTURES` captures and raises "too many captures" on opening the next, and it recurses
	once for each capture it opens, each it closes, and each quantified item it takes, and raises
	"pattern too complex" at 200 deep. Neither is a malformed pattern, so the walk above passed
	both, and both then raised inside the reader on a peer's string — `string.rep("(%d)", 33)`
	on any 33 digits, measured, and `string.rep("%d?", 230)` on 200 of them before the cost rule
	counted `?`.

	Captures are counted here and refused past the limit. The depth then needs no rule of its own:
	`patternSteps` admits at most sixteen quantified items at any length, since each multiplies
	the product by two or more, so the deepest pattern this file accepts recurses
	`2 * 32 + 16` times, well inside 200. `tests/types_runtime.luau` builds that pattern and runs
	it, so a `PATTERN_STEPS` raised far enough to matter fails there.
]]
local function scanPattern(pattern: string): (string?, PatternShape)
	local length = #pattern
	local at = 1
	local depth = 0
	local captures = 0
	local unbounded = 0
	local optional = 0
	local balanceUnbounded: number? = nil
	local balanceOptional: number? = nil

	--[[ The index of the ']' closing a set that opens at `open`, or nil. A '^' first negates, a
	     ']' first (after that) is the literal bracket, and a '%' escapes the character after it. ]]
	local function closeSet(open: number): number?
		local close = open + 1
		if string.sub(pattern, close, close) == "^" then
			close += 1
		end
		if string.sub(pattern, close, close) == "]" then
			close += 1
		end
		while close <= length and string.sub(pattern, close, close) ~= "]" do
			if string.sub(pattern, close, close) == "%" then
				close += 1
			end
			close += 1
		end
		return if close <= length then close else nil
	end

	if string.sub(pattern, 1, 1) == "^" then
		return "anchor", NO_SHAPE
	end

	while at <= length do
		local char = string.sub(pattern, at, at)
		local item = true

		if char == "(" then
			depth += 1
			captures += 1
			at += 1
			item = false
		elseif char == ")" then
			if depth == 0 then
				return "a ')' with no '(' before it", NO_SHAPE
			end
			depth -= 1
			at += 1
			item = false
		elseif char == "$" and at == length then
			return "anchor", NO_SHAPE
		elseif char == "%" then
			local next = string.sub(pattern, at + 1, at + 1)

			if next == "" then
				return "ends in a '%', which has to be followed by a class or the character it escapes",
					NO_SHAPE
			elseif next == "b" then
				if at + 3 > length then
					return "'%b' needs the two characters it balances, as in %b()", NO_SHAPE
				end
				at += 4
				item = false
				balanceUnbounded = unbounded
				balanceOptional = optional
			elseif next == "f" then
				if string.sub(pattern, at + 2, at + 2) ~= "[" then
					return "'%f' needs a set after it, as in %f[%w]", NO_SHAPE
				end
				local close = closeSet(at + 2)
				if not close then
					return "a '[' that never closes", NO_SHAPE
				end
				at = close + 1
				item = false
			elseif string.match(next, "%d") then
				return `a back-reference '%{next}', which netweave patterns do not support; spell the repeated text out`,
					NO_SHAPE
			else
				at += 2
			end
		elseif char == "[" then
			local close = closeSet(at)
			if not close then
				return "a '[' that never closes", NO_SHAPE
			end
			at = close + 1
		else
			at += 1
		end

		if item then
			local quantifier = string.sub(pattern, at, at)
			if quantifier == "*" or quantifier == "+" or quantifier == "-" then
				unbounded += 1
				at += 1
			elseif quantifier == "?" then
				optional += 1
				at += 1
			end
		end
	end

	if depth > 0 then
		return "a '(' that never closes", NO_SHAPE
	end

	if captures > MAX_CAPTURES then
		return `{captures} captures, and Lua's matcher holds {MAX_CAPTURES}. netweave reads none `
			.. `of them — a pattern here only says yes or no — so drop the parentheses`,
			NO_SHAPE
	end

	return nil,
		{
			unbounded = unbounded,
			optional = optional,
			balanceUnbounded = balanceUnbounded,
			balanceOptional = balanceOptional,
		}
end

--[[
	Does: checks the text that goes between the brackets of a character class, and returns what
	      is wrong with it as a phrase, or nil. Two things are wrong: a `]` that would close the
	      set before its end, and a lone `%` at the end
	Effects: none
	On error: never raises; the problem is the return value, for the caller's message
	Requires: `charset` is a string, without the brackets. It does not check the class any
	          further — the caller runs `scanPattern` over `[charset]` for the rest

	The body of a set, as Lua reads one: a leading `^` negates, a `]` first is literal, `%`
	escapes the next byte, and the first other `]` closes the set. The caller supplies the
	brackets, so a close inside the body is the one thing this has to find.
]]
local function classProblem(charset: string): string?
	local length = #charset
	local at = if string.sub(charset, 1, 1) == "^" then 2 else 1

	if string.sub(charset, at, at) == "]" then
		at += 1
	end

	while at <= length do
		local char = string.sub(charset, at, at)

		if char == "%" then
			if at == length then
				return "it ends with a lone %, which escapes nothing"
			end

			at += 2
		elseif char == "]" then
			return "a ] inside it closes the set early, and what follows would sit outside the brackets"
		else
			at += 1
		end
	end

	return nil
end

--[[
	Does: applies `t.string`'s third argument to a string descriptor that is being built. With
	      `options` nil it does nothing. Otherwise it checks the table and its three possible
	      keys, and records `utf8 = true` and the pattern on the descriptor. A `charset` is
	      recorded as the pattern `[charset]*`; `utf8 = false` records nothing
	Effects: writes `utf8` and `pattern` onto `constrained`, the caller's table. `options` is
	         read and not kept
	On error: raises through `check`, each message starting `[netweave] t.string`: options that
	          are not a table, an option that is not `utf8`, `pattern` or `charset`, a value of
	          the wrong type, `charset` and `pattern` together, an empty one, a charset that is
	          not a character class, a pattern that carries its own anchor, a pattern that is not
	          well formed or has more than 32 captures, and a pattern whose worst case passes
	          65536 matcher steps — `max ^ unbounded * 2 ^ optional`, or the same product taken
	          at its last `%b` with one more factor of `max` (`patternSteps`). Declaration time;
	          never wire data
	Requires: `constrained` is not frozen yet and already has its `max`, which the cost rule
	          reads. `ranged` calls this before `descriptor` freezes the table
]]
local function refineText(constrained: any, options: any)
	if options == nil then
		return
	end

	check(
		type(options) == "table",
		`t.string's options come as a table: t.string(0, 24, \{ utf8 = true \}). Got {typeof(options)}`
	)

	for key in options do
		check(
			TEXT_OPTIONS[key] == true,
			`t.string has no option \`{tostring(key)}\`. The three are utf8, pattern and charset — `
				.. `check the spelling, because an option that is ignored looks exactly like one that passed`
		)
	end

	local wantsUtf8 = options.utf8

	if wantsUtf8 ~= nil then
		check(type(wantsUtf8) == "boolean", `t.string's \`utf8\` takes a boolean, got {typeof(wantsUtf8)}`)

		--[[ `false` records nothing. A descriptor that carries the default is a descriptor two peers
		     can spell differently and hash differently for no reason. ]]
		constrained.utf8 = wantsUtf8 or nil
	end

	local pattern = options.pattern
	local charset = options.charset

	--[[
		A set is a pattern with one class and one repetition, stored as that pattern: the reader,
		the writer and the protocol signature then have one attribute to carry, and a peer that
		spelled the same set as a pattern agrees with one that spelled it as a set. What the option
		adds is the guarantee — a class with `*` is one unbounded item and nothing else, which the
		rule below admits at any length, so a set can never be refused for cost the way a pattern can (M4-1, the
		matcher-cost finding; `PLAN-M5` phase 5).
	]]
	if charset ~= nil then
		check(type(charset) == "string", `t.string's \`charset\` takes a string, got {typeof(charset)}`)
		check(
			pattern == nil,
			"t.string takes `charset` or `pattern`, not both: a charset is the pattern [charset]*, so "
				.. "write the set into the pattern if the pattern needs more than a set"
		)
		check(
			charset ~= "",
			"t.string's `charset` is empty, which admits no byte at all. Use a length of 0..0 if that is what you meant"
		)

		--[[ Two walks: the class walk, for a `]` that would close the set early and leave the rest
		     outside it (`"%w]"` between brackets scans as the well-formed set `[%w]` followed by a
		     literal bracket, not the set the author wrote), then the pattern walk over the whole
		     thing for everything else the grammar refuses. ]]
		local problem = classProblem(charset) or scanPattern(`[{charset}]`)

		check(
			problem == nil,
			`t.string's \`charset\` "{charset}" is not a Lua character class: {problem or ""}. Write `
				.. `what goes between the brackets — %w_ for word characters, a-z for a range, ^%c for `
				.. `anything but a control character, %] for a bracket`
		)

		pattern = `[{charset}]*`
	end

	if pattern ~= nil then
		check(type(pattern) == "string", `t.string's \`pattern\` takes a string, got {typeof(pattern)}`)
		check(
			pattern ~= "",
			"t.string's `pattern` is empty, which matches only an empty string. Use a length of 0..0 if that is what you meant"
		)

		local problem, shape = scanPattern(pattern)

		check(
			problem ~= "anchor",
			`t.string's \`pattern\` "{pattern}" carries its own anchor, and netweave adds one — the `
				.. `two together match a literal ^ or $. Write the pattern for the whole value and `
				.. `leave the anchors off; a literal dollar at the end is %$`
		)

		check(
			problem == nil,
			`t.string's \`pattern\` "{pattern}" is not a Lua pattern: {problem or ""}. It would raise `
				.. `on a peer's string rather than refuse it, so it is refused here`
		)

		--[[
			`max` is the length of the value the matcher runs over, and it is the attacker's choice
			up to that bound. The rule is on the product, so a short field keeps its two `.*`.

			Two products, and the larger is the cost. The first is every way through the whole
			pattern. The second is every way of *arriving at* the last `%b`, times the `max` bytes
			it then scans — one more factor of `max`, which `patternSteps` takes as one more
			unbounded item. A lone `%b()` is therefore `max`, inside the budget at any length, and
			`.-%b()` is `max^2`.
		]]
		local max = constrained.max
		local unbounded = shape.unbounded
		local optional = shape.optional
		local steps = patternSteps(max, unbounded, optional)
		local scanning = false

		if shape.balanceUnbounded and shape.balanceOptional then
			local behind = patternSteps(max, shape.balanceUnbounded + 1, shape.balanceOptional)

			if behind > steps then
				steps = behind
				unbounded = shape.balanceUnbounded + 1
				optional = shape.balanceOptional
				scanning = true
			end
		end

		--[[ The message is only worth building for a pattern that is refused: it is a dozen
		     interpolations, and `check` takes its message already made. ]]
		if steps > PATTERN_STEPS then
			local base = math.max(max, 2)
			local product = if unbounded > 0 and optional > 0
				then `{base}^{unbounded} x 2^{optional}`
				elseif unbounded > 0 then `{base}^{unbounded}`
				else `2^{optional}`

			local counted = if scanning
				then `its %b scans to the end of the value every time the matcher reaches it, and `
					.. `it stands behind {unbounded - 1} unbounded (*, + or -) and {optional} `
					.. `optional (?) items, so it is reached once for every way through those`
				else `{unbounded} of its items are unbounded (*, + or -) and try every length, `
					.. `{optional} are optional (?) and try two, and the matcher tries every `
					.. `combination before it gives up`

			local allowed = affordableLength(unbounded, optional)
			local shorter = if allowed
				then `Lower the maximum to {allowed} or fewer, or say`
				else `No maximum is short enough for that many, so say`

			check(
				false,
				`t.string's \`pattern\` "{pattern}" can cost about {product} matcher steps on a `
					.. `hostile value as long as the maximum, {max}, and {PATTERN_STEPS} is the most a `
					.. `declaration may: {counted}. {shorter} "up to n" with the length instead of `
					.. `with the pattern — one class with one repetition is a single pass at any `
					.. `length: t.string(0, 3, \{ charset = "%w" \}) for up to three word `
					.. `characters, or "%a%d*" under a maximum of 4 for a letter and up to three `
					.. `digits`
					.. if scanning then `. A %b at the front of the pattern is reached once` else ""
			)
		end

		constrained.pattern = pattern
	end
end

--[[
	Does: builds a schema value that is usable bare and callable with a range: `t.u8`, `t.string`,
	      `t.buffer` and the other numbers. Bare, it is a copy of `base`. Called as
	      `(min, max, extra)`, it returns a new plain descriptor — `base` with `min` and `max`
	      replaced, and with what `refine` adds for `extra` — which is not callable again.
	      `label` is the name the messages use
	Effects: the value returned is frozen and registered in `constructed`; so is every descriptor
	         a call makes. `base` is kept by the closure and never changed, and is itself
	         neither frozen nor registered
	On error: none at build. A call raises through `check`: `[netweave] <label> range needs a
	          numeric minimum` (or maximum), `…range has min A above max B` (NaN lands here),
	          `…range A..B is outside C..D` (the encoding's own limits), `…range A..B is not
	          whole…` for every encoding but `f32` and `f64` and for a length, and `…takes a
	          minimum and a maximum and nothing after them…` when a third argument is given to
	          anything but `t.string`; plus whatever `refine` raises. Declaration time; never
	          wire data
	Requires: `base` has `kind`, `min` and `max`, the widest range a call may ask for. `refine`,
	          when given, writes onto the table it is passed and must not keep it
]]
local function ranged(base: { [string]: any }, label: string, refine: ((any, any) -> ())?): any
	local self = table.clone(base)

	--[[
		Whole bounds, unless the encoding itself carries a fraction.

		`t.u8(0.5, 2.5)` type-checked, lowered and encoded — and delivered a different number than
		was sent, with no rejection anywhere: the offset became 0.5, the writer's whole-number test
		passed on the *value*, `buffer.writeu8(1 - 0.5)` truncated, and the reader added 0.5 back.
		Sent 1, got 0.5. That is the failure M3 phase 9 closed for fractional values, re-opened one
		level up by the bound (M4 report).

		The same applies to `t.string` and `t.buffer`, whose range is a **length**: half a byte is
		not a length, and a fractional one would reach the length prefix.
	]]
	local whole = not FRACTIONAL[base.encoding or ""]

	local callable = setmetatable(
		self,
		table.freeze({
			__call = function(_self: any, min: number, max: number, extra: any): any
				check(type(min) == "number", `{label} range needs a numeric minimum`)
				check(type(max) == "number", `{label} range needs a numeric maximum`)
				check(min <= max, `{label} range has min {min} above max {max}`)
				check(
					min >= base.min and max <= base.max,
					`{label} range {min}..{max} is outside {base.min}..{base.max}`
				)
				check(
					not whole or (min % 1 == 0 and max % 1 == 0),
					`{label} range {min}..{max} is not whole, and this one counts in whole numbers. `
						.. `Round the bounds — or use t.f32 or t.f64 if the value really is fractional`
				)

				local constrained = table.clone(base)
				constrained.min = min
				constrained.max = max

				--[[ Only `t.string` takes a third argument, and everything else refuses one rather
				     than dropping it. `t.u8(0, 10, { utf8 = true })` is a mistake with an obvious
				     cause and no symptom, which is the shape this repository keeps finding. ]]
				if refine then
					refine(constrained, extra)
				else
					check(
						extra == nil,
						`{label} takes a minimum and a maximum and nothing after them. Only t.string `
							.. `has options, and they are utf8 and pattern`
					)
				end

				return descriptor(constrained)
			end,
		})
	)

	return constructor(table.freeze(callable))
end

local t = {}

local function number(encoding: Encoding): any
	local bounds = ENCODING_RANGE[encoding]
	return ranged({
		kind = "number" :: Kind,
		encoding = encoding,
		min = bounds.min,
		max = bounds.max,
	}, encoding)
end

--[=[
	@prop u8 Ranged<number>
	@within Types
	An integer in `0..255`. `t.u8(0, 10)` narrows it further.
]=]
t.u8 = number("u8") :: Ranged<number>

--[=[
	@prop u16 Ranged<number>
	@within Types
	An integer in `0..65535`.
]=]
t.u16 = number("u16") :: Ranged<number>

--[=[
	@prop u32 Ranged<number>
	@within Types
	An integer in `0..4294967295`.
]=]
t.u32 = number("u32") :: Ranged<number>

--[=[
	@prop u53 Ranged<number>
	@within Types

	A whole number in `0..9007199254740992`, which is every integer a Luau double holds exactly.

	```lua
	owner = t.u53,                  -- a UserId
	stamp = t.u53(0, 2 ^ 42),       -- milliseconds, narrowed
	```

	Eight bytes bare, and **narrowed like any other integer**: a range whose span fits four bytes or
	fewer takes that instead, so `t.u53(1, 1000)` is two.

	:::note
	Before this existed the widest integer was `t.u32` and a `UserId` had to be declared `t.f64` —
	a float, whose wholeness only the *writer* refused. A peer sending `1.5` on a field a game reads
	as an id got 1.5 delivered, and `Players:GetPlayerByUserId`, a table key and a datastore write
	all behave differently for it. This is checked on both sides.
	:::
]=]
t.u53 = number("u53") :: Ranged<number>

--[=[
	@prop i8 Ranged<number>
	@within Types
	A signed integer in `-128..127`.
]=]
t.i8 = number("i8") :: Ranged<number>

--[=[
	@prop i16 Ranged<number>
	@within Types
	A signed integer in `-32768..32767`.
]=]
t.i16 = number("i16") :: Ranged<number>

--[=[
	@prop i32 Ranged<number>
	@within Types
	A signed integer in `-2147483648..2147483647`.
]=]
t.i32 = number("i32") :: Ranged<number>

--[=[
	@prop i53 Ranged<number>
	@within Types

	[Types.u53] with a sign: a whole number in `-9007199254740992..9007199254740992`.

	A balance that can go negative, a signed offset from an epoch, a difference between two ids.
	Eight bytes bare, and narrowed the same way — `t.i53(-1000, 1000)` is two.
]=]
t.i53 = number("i53") :: Ranged<number>

--[=[
	@prop f32 Ranged<number>
	@within Types

	A single-precision float, four bytes, up to ±3.4028235e38.

	A range on a float validates but never narrows the storage — subtracting a lower bound and
	storing it smaller would change which values are representable, which is not what the schema
	said.

	:::caution
	**About seven significant digits.** Every integer up to 16,777,216 is exact and past that they
	come back rounded: 16777217 arrives as 16777216, silently, because that is what the encoding is.
	Use `t.f64` where a large number has to be exact, `t.u32` or `t.i32` where it is an integer, or
	[Types.quantized] where a bounded range needs fewer bytes than either.
	:::
]=]
t.f32 = number("f32") :: Ranged<number>

--[=[
	@prop f64 Ranged<number>
	@within Types

	A double-precision float, eight bytes, up to ±1.7976931348623157e308 — every number Luau has,
	`inf` and NaN excepted.

	Integers are exact to 2^53, which is every `UserId`, every timestamp in milliseconds and every
	currency balance a game will hold.
]=]
t.f64 = number("f64") :: Ranged<number>

--[=[
	@within Types
	@function quantized
	@param min number -- the lowest value the field carries
	@param max number -- the highest
	@param step number -- the smallest difference the wire keeps
	@return Type<number>
	@error "t.quantized takes a minimum, a maximum and a step and nothing after them" -- a fourth argument
	@error "quantized needs a numeric minimum" -- or maximum, or step: one of the three is not a number
	@error "quantized range has min A at or above max B" -- also what a NaN bound gets
	@error "quantized step S is not above zero" -- zero, negative or NaN
	@error "quantized step S is wider than the R it divides" -- the step is larger than the range
	@error "is N steps of S, which is not a whole number of them" -- the range does not divide evenly
	@error "is N levels, past the 4294967295 a four-byte count holds" -- too fine a step for the range

	A fractional value carried as **the number of steps from `min`** — the one range on a float that
	narrows the storage.

	```lua
	normal = t.quantized(-1, 1, 2 / 254),    -- one byte, where t.f32 is four
	yaw    = t.quantized(-180, 180, 0.25),   -- 1440 levels, two bytes
	```

	`t.f32` costs four bytes whatever range you declare, because subtracting a lower bound from a
	float and storing it smaller changes which values are representable — so a range on a float
	validates and nothing more. This is the declaration that says how much precision you actually
	need, and the layout then spends what that precision costs: one byte up to 256 levels, two up to
	65,536, four beyond.

	:::caution
	**The value comes back rounded to the nearest step**, and that is the trade rather than a defect
	— it is written into the declaration instead of hidden in the encoding. `t.quantized(-1, 1,
	2 / 254)` sent `0.5` returns `0.49606…`. Use `t.f32` where the exact bits matter, or a smaller
	step where they nearly do.
	:::

	:::note
	The range has to divide into a whole number of steps. `t.quantized(0, 100, 3)` is 33.3 of them
	and is refused here rather than rounded silently, because which end moves is the author's call
	and not netweave's.
	:::
]=]
function t.quantized(min: number, max: number, step: number, ...: any): Type<number>
	check(
		select("#", ...) == 0,
		`t.quantized takes a minimum, a maximum and a step and nothing after them, got `
			.. `{select("#", ...) + 3} arguments. An argument that is dropped looks exactly like one `
			.. `that was applied`
	)
	check(type(min) == "number", "quantized needs a numeric minimum")
	check(type(max) == "number", "quantized needs a numeric maximum")
	check(type(step) == "number", "quantized needs a numeric step")
	check(min < max, `quantized range has min {min} at or above max {max}. Put the smaller one first`)
	check(
		step > 0,
		`quantized step {step} is not above zero. The step is how far apart two `
			.. `neighbouring values are, so it is a positive number smaller than the range`
	)
	check(
		step <= max - min,
		`quantized step {step} is wider than the {max - min} it divides. One step across the whole `
			.. `range is the coarsest this gets; anything wider carries no information`
	)

	local levels = (max - min) / step
	local whole = math.floor(levels + 0.5)

	--[[ Relative, because `2 / (2 / 254)` is 254.00000000000003 and the declaration that produced it
	     is exactly the one this is for. What it refuses is a range genuinely off a step boundary. ]]
	check(
		math.abs(levels - whole) <= 1e-9 * math.max(1, whole),
		`quantized range {min}..{max} is {levels} steps of {step}, which is not a whole number of `
			.. `them. Move a bound or change the step so it divides evenly — netweave will not pick `
			.. `which one for you`
	)

	check(
		whole <= 4294967295,
		`quantized range {min}..{max} in steps of {step} is {whole} levels, past the 4294967295 a `
			.. `four-byte count holds. Use a larger step, or t.f64 if the value really needs that `
			.. `much precision`
	)

	return descriptor({
		kind = "number" :: Kind,
		min = min,
		max = max,
		step = step,
	})
end

--[=[
	@prop boolean Type<boolean>
	@within Types

	One bit, not one byte. Booleans, optional presence markers and small enum tags share a bitfield
	per struct, so twelve of these cost two bytes rather than twelve.
]=]
t.boolean = descriptor({ kind = "boolean" :: Kind }) :: Type<boolean>

--[=[
	@prop string Text
	@within Types

	A length-prefixed string, up to 65535 bytes. `t.string(0, 64)` bounds the length and shrinks
	the prefix.

	A third argument says what the bytes may **contain**:

	```lua
	name = t.string(1, 20, { utf8 = true, pattern = "[%w_]+" }),
	```

	  * `utf8` — the bytes decode as UTF-8. Roblox's own text APIs assume this, and invalid bytes
	    surface later as an error in game code with no packet to point at.
	  * `pattern` — a Lua pattern the **whole** value must match. netweave anchors it, so
	    `"[%w_]+"` means the entire string is word characters rather than "contains one".

	Both are checked on the way out *and* on the way in: a value the schema forbids is a raise at
	the `:send` that wrote it, and a peer's is a refused packet.

	A pattern has a **cost**, and a peer chooses the string it runs over. Lua's matcher backtracks:
	it tries every way an item can match before it gives up. An unbounded item (`*`, `+` or `-`)
	can match any length, so `k` of them are about `max^k` attempts on a hostile string —
	`(.*)@(.*)%.(.*)` over the default 65,535 bytes is 34 seconds per packet, inside any `rate`.
	An optional item (`?`) can match one byte or none, so `q` of them are `2^q`: twenty-four `%w?`
	in a row are a quarter of a second on a 24-byte string. `t.string` refuses a pattern whose
	`max^k * 2^q` passes 2^16 — two unbounded items need a `max` of 256 or less, three need 40,
	sixteen optional items are the most at any length, and each optional item beside an unbounded
	one halves the `max` it may have. One unbounded item alone is a single pass at any length.

	So say "up to n" with the length, not with the pattern: `t.string(0, 3, { charset = "%w" })`
	is up to three word characters and costs one pass, where `%w?%w?%w?` is eight attempts.
	`[%w_]+` is one item and costs nothing.

	`%b` is counted too. It scans to the end of the value each time the matcher reaches it, so
	behind an unbounded item it costs that item's `max` again: `.-%b()` is held to a `max` of 256,
	and `%b()` alone, or first in the pattern, is a single pass.

	An unbounded item over a `max` of 1 or 0 counts as an optional one.

	A pattern may hold at most 32 captures. Lua's matcher raises on the 33rd while it is matching
	— on the value, not on the pattern — so `t.string` refuses the pattern instead. Parentheses
	buy nothing here in any case: netweave asks a pattern yes or no and reads no capture.

	:::caution
	A pattern is a promise about shape, not about safety. It cannot make a string safe to
	concatenate into a query or a rich-text label — it only means the string is the shape you said.
	Escaping is still the caller's job.
	:::
]=]
t.string = ranged({
	kind = "string" :: Kind,
	min = 0,
	max = MAX_LENGTH,
}, "string", refineText) :: Text

--[=[
	@prop buffer Ranged<buffer>
	@within Types
	A length-prefixed buffer, up to 65535 bytes.
]=]
t.buffer = ranged({
	kind = "buffer" :: Kind,
	min = 0,
	max = MAX_LENGTH,
}, "buffer") :: Ranged<buffer>

--[[
	Does: builds a schema value that is usable bare and callable with a component schema:
	      `t.vector2`, `t.vector3`, `t.unitVector3` and `t.cframe`. Bare, it is a copy of `base`.
	      Called as `(component)`, it returns a new plain descriptor — `base` with `element` set
	      to the component and `encoding` removed — which is not callable again. `label` is the
	      name the messages use, and `axes` the number they quote
	Effects: the value returned is frozen and registered in `constructed`; so is every descriptor
	         a call makes. The component is kept by reference as that descriptor's `element`
	On error: none at build. A call raises through `check`: `[netweave] <label> takes one
	          component schema and nothing after it…`, `…needs a netweave type for its
	          components, got <type>` (or `a table netweave did not build`), `…carries N
	          numbers, and its component schema is a <kind>…`, and for `unitVector3` `…is a direction, and its components are fractions
	          in -1..1…` (an integer component) and `…its components reach -1 and 1; this one
	          covers A..B…`. Declaration time; never wire data
	Requires: none at build. The component has to be a schema this module built (`constructed`)
	          whose `kind` is "number"; a hand-made table with that `kind` is refused

	A vector, callable with the schema its components are carried at.

	Bare, a vector is three `f32` and **unbounded**: a position of `1e38` on an `intent` passes
	`parse`, and `t.unitVector3` covers directions only (M4 report). Naming a component schema is
	how a position says where the map is, and it narrows the storage at the same time, because
	everything a number type knows is reused per component — a range, a declared minimum subtracted,
	a quantisation step.

	The component has to be a number and cannot be optional: a vector with two components is not a
	vector, and there is no bit to spend saying so — a vector opens no scope of its own.
]]
local function vectored(base: { [string]: any }, label: string, axes: number): any
	local self = table.clone(base)

	local callable = setmetatable(
		self,
		table.freeze({
			__call = function(_self: any, component: any, ...: any): any
				check(
					select("#", ...) == 0,
					`{label} takes one component schema and nothing after it, got `
						.. `{select("#", ...) + 1} arguments. An argument that is dropped looks `
						.. `exactly like one that was applied`
				)

				--[[ ~~The kind test rather than `isType`, which is defined further down … Since
				     `PLAN-M5` phase 3 a forged table is refused either way.~~ **It was not** (M6
				     audit, DOC-1). This asked `type(component) == "table"` and then the kind, so
				     `t.vector3({ kind = "number", min = 0, max = 10 })` came back as a value `isType`
				     calls a type — three bytes a peer could send anything into, with none of what
				     `ranged` checks about a range — and without the bounds `Ir.lower` died on it in
				     the VM's words. `isType` is still further down; the set it asks is not. ]]
				check(
					constructed[component] == true,
					`{label} needs a netweave type for its components, got `
						.. `{if type(component) == "table"
							then "a table netweave did not build"
							else typeof(component)}. `
						.. `Use t.f32, a narrowed integer like t.i16(-2048, 2048), or t.quantized`
				)
				check(
					component.kind == "number",
					`{label} carries {axes} numbers, and its component schema is a `
						.. `{tostring(component.kind)}. Use t.f32, a narrowed integer like `
						.. `t.i16(-2048, 2048), or t.quantized`
				)

				--[[
					A unit vector's components are in [-1, 1] and almost never whole, so a component
					that is an integer can represent six directions, an unsigned one three, and a
					range that stops short of ±1 none along that axis. The writer refuses a
					fractional value in an integer component and the reader's tolerance widens only
					for a quantised step, so `t.unitVector3(t.u8)` lowered to three bytes and refused
					almost every honest direction — the `t.array(x, 1.5)` shape one level up (M4-1).
				]]
				if base.unit then
					local fractional = FRACTIONAL[component.encoding or ""] == true or component.step ~= nil
					local low = if component.min ~= nil then component.min else -math.huge
					local high = if component.max ~= nil then component.max else math.huge

					check(
						fractional,
						`{label} is a direction, and its components are fractions in -1..1; a `
							.. `{tostring(component.encoding)} component can hold only whole numbers. `
							.. `Use t.f32, or t.quantized(-1, 1, 2 / 254) for one byte per axis`
					)
					check(
						low <= -1 and high >= 1,
						`{label} is a direction, and its components reach -1 and 1; this one covers `
							.. `{low}..{high}. Declare the component over -1..1 or wider`
					)
				end

				local constrained = table.clone(base)
				constrained.element = component
				constrained.encoding = nil

				return descriptor(constrained)
			end,
		})
	)

	return constructor(table.freeze(callable))
end

--[=[
	@prop vector2 Componented<Vector2>
	@within Types

	Two `f32` components, or two of whatever you name: `t.vector2(t.i16(-1024, 1024))` is four bytes.
]=]
t.vector2 =
	vectored({ kind = "vector2" :: Kind, encoding = "f32" :: Encoding }, "vector2", 2) :: Componented<Vector2>

--[=[
	@prop vector3 Componented<Vector3>
	@within Types

	Three `f32` components — twelve bytes, and **unbounded**.

	```lua
	position = t.vector3(t.i16(-2048, 2048)),   -- six bytes, and off the map is refused
	```

	A component schema is the difference between "a Vector3 arrived" and "a Vector3 inside the world
	arrived". Bare, `1e38` on an `intent` is a legal position; naming the range makes it a refusal at
	`parse` with the bounds in the message, and pays for itself in bytes.

	:::caution
	Unbounded is not unchecked: a component that is NaN or an infinity is refused on arrival, and
	since the M6 audit at the sender as well — `[netweave] field "<path>" holds a vector3 with a
	component that is not finite` — because a value no receiver takes should fail where game code
	passed it. [Types.vector2] and [Types.cframe] are held to the same.
	:::

	:::note
	The component is a schema netweave built: `t.f32`, a narrowed integer, [Types.quantized]. A
	table that only looks like one — `{ kind = "number", min = 0, max = 10 }` — is refused with
	"needs a netweave type for its components, got a table netweave did not build", as every other
	constructor refuses it; until the M6 audit these four took it. [Types.vector2],
	[Types.unitVector3] and [Types.cframe] are held to the same.
	:::
]=]
t.vector3 =
	vectored({ kind = "vector3" :: Kind, encoding = "f32" :: Encoding }, "vector3", 3) :: Componented<Vector3>

--[=[
	@prop unitVector3 Componented<Vector3>
	@within Types

	A direction: a `Vector3` validated to unit length on arrival — and where it is sent.

	This is the check a shooter would otherwise write by hand in every handler, and forgetting it
	once is how a client sends a 10,000-stud "direction".

	:::caution
	The sender is held to it too. A `:send`, a `nw.validate` or a replicated store holding a
	vector the receiver would refuse — a zero vector, the NaN its `.Unit` is, a length off 1 by
	more than 0.001 — raises `[netweave] field "<path>" holds a vector3 of length …` where the
	value was passed, rather than being written and refused by every peer it reaches.
	:::

	```lua
	direction = t.unitVector3(t.quantized(-1, 1, 2 / 254)),   -- three bytes instead of twelve
	```

	:::note
	A quantised direction does not land exactly on the unit sphere, so the length check widens by
	what the step can move it — `sqrt(3)` half-steps, derived rather than guessed. Naming a component
	coarse enough to matter is therefore a wider tolerance rather than a refusal, and the coarser the
	step the less "unit" promises.
	:::
]=]
t.unitVector3 = vectored({
	kind = "vector3" :: Kind,
	encoding = "f32" :: Encoding,
	unit = true,
}, "unitVector3", 3) :: Componented<Vector3>

--[=[
	@prop cframe Componented<CFrame>
	@within Types

	Position and rotation: twenty-four bytes bare, and callable with the schema the **position** is
	carried at, which also makes the rotation compact.

	```lua
	pose = t.cframe,                          -- three f32 and an axis-angle vector, 24 bytes
	pose = t.cframe(t.i16(-2048, 2048)),      -- six bytes of position, six of rotation, two bits
	```

	Named, the rotation travels as a quaternion with its largest component dropped: three `i16`
	and a two-bit index in the enclosing bitfield, against twelve bytes of axis-angle. The rotation
	comes back within 1e-4 radians of what was sent — five runs of 200,000 random rotations measured
	6.1e-5 to 6.4e-5, `spike/additions/f_quaternion.luau` — and the position is whatever the
	component says, refused off the map like a vector's.
]=]
t.cframe = vectored({ kind = "cframe" :: Kind }, "cframe", 3) :: Componented<CFrame>

--[=[
	@prop color3 Type<Color3>
	@within Types
	Three bytes: each channel as 0 to 255.

	:::caution
	Channels are clamped to 0..1 and carried as bytes. A `Color3` can hold a channel above 1 — an
	overbright light, neon — and three bytes cannot, so `Color3.new(2, 0, 0)` arrives as
	`(1, 0, 0)`, and any colour arrives rounded to the nearest 1/255. Send the brightness as its
	own number if the receiver needs it.

	A NaN channel is the one colour refused: no byte means it, so the send raises
	`[netweave] field "<path>" holds a color3 with a channel that is NaN` where the value was
	passed.
	:::
]=]
t.color3 = descriptor({ kind = "color3" :: Kind }) :: Type<Color3>

--[=[
	@prop instance Classed
	@within Types

	An instance, carried alongside the buffer rather than in it. `t.instance("Sound")` rejects
	anything that is not a `Sound`.

	:::note
	The payload type stays `Instance` even when a class is named — Luau cannot resolve a class-name
	string to its type, so narrow it yourself if you need the specific class.
	:::
]=]
t.instance = (function(): Classed
	local base = { kind = "instance" :: Kind }
	local self = table.clone(base)

	local callable = setmetatable(
		self,
		table.freeze({
			__call = function(_self: any, className: string, options: any, ...: any): Type<Instance>
				check(
					select("#", ...) == 0,
					`t.instance takes a class and an options table and nothing after them, got `
						.. `{select("#", ...) + 2} arguments. An argument that is dropped looks exactly `
						.. `like one that was applied`
				)
				check(type(className) == "string", "instance class must be a string")

				local constrained = table.clone(base)
				constrained.class = className

				if options ~= nil then
					check(
						type(options) == "table",
						`t.instance's options come as a table: t.instance("BasePart", `
							.. `\{ descendantOf = workspace \}). Got {typeof(options)}`
					)

					for key in options do
						check(
							key == "descendantOf",
							`t.instance has no option \`{tostring(key)}\`. The one is descendantOf — `
								.. `check the spelling, because an option that is ignored looks exactly `
								.. `like one that passed`
						)
					end

					local root = options.descendantOf

					if root ~= nil then
						check(
							typeof(root) == "Instance",
							`t.instance's \`descendantOf\` takes the container itself, not a name: `
								.. `t.instance("BasePart", \{ descendantOf = workspace \}). Got `
								.. `{typeof(root)}`
						)

						constrained.descendantOf = root
					end
				end

				return descriptor(constrained)
			end,
		})
	)

	return (constructor(table.freeze(callable)) :: any) :: Classed
end)()

--[=[
	@prop player Type<Player>
	@within Types

	A `Player`, which is [Types.instance] with the payload type Luau cannot get from a class name.

	```lua
	target = t.player,
	```

	:::caution
	**A `Player` object that arrives is not necessarily a player who is here.** `IsA("Player")` is
	still true for someone who left the instant before the packet was written, and the reference the
	sender used keeps it alive. Where the sender's own identity is what you need, `ctx.player` is the
	server's answer and cannot be chosen by anybody; this is for naming *another* player, and what
	makes that name current is the roster, not the type.
	:::
]=]
t.player = descriptor({ kind = "instance" :: Kind, class = "Player" }) :: Type<Player>

--[=[
	@within Types
	@function isType
	@param value any
	@return boolean
	@private

	Whether this module built `value`.

	Not a shape test: a table with a string `kind` used to pass, so every bound, every sorted order
	and every non-empty enum the constructors check was advisory (M4 report finding 7). `Channel` and
	`Trust` ask through here rather than repeating the test, because there is only one set.
]=]
function t.isType(value: any): boolean
	return constructed[value] == true
end

local function isType(value: any): boolean
	return constructed[value] == true
end

--[[
	A default is checked here, at the declaration, by the bounds the descriptor already carries —
	not by the codec, which this module cannot require. The kinds are the ones whose `==` is value
	equality, because the writer decides "is this the default" with it, and a string or a number
	is also what a default *is* to the game: the value the field has when nobody set it.
]]
local INTEGER: { [string]: boolean } = {
	u8 = true,
	u16 = true,
	u32 = true,
	u53 = true,
	i8 = true,
	i16 = true,
	i32 = true,
	i53 = true,
}

--[[
	Does: checks the second argument of `t.optional` against the schema it is the default of. A
	      number field takes a finite number inside the field's range, whole when the field is
	      an integer encoding and on a step when it is quantised; a string field a string whose
	      length is inside the field's, valid UTF-8 where the field says `utf8`, and matching
	      the field's pattern where it has one; a boolean field a boolean; an enum field one of
	      its variants. It returns nothing
	Effects: none. It runs the field's pattern once over the default, which is the game's own
	         constant and no longer than the field allows
	On error: raises `[netweave] t.optional's default…` through `check` for a default of the
	          wrong type, not finite, out of range, not whole, off its step, of the wrong length,
	          not valid UTF-8, not matching the pattern, or not a variant; and `[netweave]
	          t.optional takes a default only for a number, a string, a boolean or an enum, not a
	          <kind>…`, also through `check`, for any other kind of field. Declaration time; never
	          wire data
	Requires: `inner` is a schema value (the caller has asked `isType`) and `default` is not
	          nil. A float field's default is not asked to be exactly what `f32` can hold: a
	          value equal to the default is never written, so the reader hands back the
	          declaration's own number and not a rounded one

	**A default is a value the field itself accepts** (M6 audit, `M6-34`). The length was asked
	and the contents were not, so `t.optional(t.string(1, 8, { pattern = "%d+" }), "abc")` was a
	declaration, and the field then *read* as `"abc"` whenever a peer left it out — a string its
	own pattern refuses, inside a `Trusted<T>`, with the writer treating `"abc"` as "absent" and
	never checking it. The same for bytes that are not UTF-8 on a `utf8` field, and for a number
	between two steps of a `t.quantized`, which a sent value could never be.

	The pattern is anchored here as `Serdes` anchors it, because the descriptor stores what the
	author wrote; this module cannot require the codec, so the two lines are the same test written
	twice. The step uses `t.quantized`'s own tolerance: `0.3` on a step of `0.1` is three steps to
	within a rounding of the division, and refusing it would refuse the declaration the type is
	for.
]]
local function checkDefault(inner: { [string]: any }, default: any)
	local kind = inner.kind
	local given = type(default)

	if kind == "number" then
		check(given == "number", `t.optional's default for a number field is a number, got {given}`)
		check(
			default == default and default ~= math.huge and default ~= -math.huge,
			"t.optional's default is not finite"
		)
		check(
			(inner.min == nil or default >= inner.min) and (inner.max == nil or default <= inner.max),
			`t.optional's default {default} is outside the field's range {tostring(inner.min)}..{tostring(
				inner.max
			)}`
		)
		check(
			not INTEGER[inner.encoding] or default % 1 == 0,
			`t.optional's default {default} is not whole, and the field is an integer`
		)

		local step = inner.step

		if step then
			local levels = (default - inner.min) / step
			local whole = math.floor(levels + 0.5)

			check(
				math.abs(levels - whole) <= 1e-9 * math.max(1, whole),
				`t.optional's default {default} is not on the field's step: {inner.min} + n × {step} `
					.. `reaches {inner.min + math.floor(levels) * step} and {inner.min + math.ceil(levels) * step} `
					.. `around it, and a value that is sent can only ever arrive as one of those. Use `
					.. `one of them as the default`
			)
		end
	elseif kind == "string" then
		check(given == "string", `t.optional's default for a string field is a string, got {given}`)
		check(
			#default >= (inner.min or 0) and #default <= (inner.max or MAX_LENGTH),
			`t.optional's default is {#default} bytes, outside the field's length {tostring(inner.min)}..{tostring(
				inner.max
			)}`
		)
		check(
			not inner.utf8 or utf8.len(default) ~= nil,
			`t.optional's default is not valid UTF-8, and the field is declared utf8 = true. A peer `
				.. `that leaves the field out would be handed bytes the field refuses when they are sent`
		)
		check(
			inner.pattern == nil or string.find(default, `^{inner.pattern}$`) ~= nil,
			`t.optional's default "{default}" does not match the field's own pattern `
				.. `{tostring(inner.pattern)}. A peer that leaves the field out would be handed a `
				.. `value the field refuses when it is sent; use a default the pattern accepts`
		)
	elseif kind == "boolean" then
		check(given == "boolean", `t.optional's default for a boolean field is a boolean, got {given}`)
	elseif kind == "enum" then
		check(
			given == "string" and table.find(inner.variants, default) ~= nil,
			`t.optional's default {tostring(default)} is not a variant of the enum`
		)
	else
		check(
			false,
			`t.optional takes a default only for a number, a string, a boolean or an enum, `
				.. `not a {tostring(kind)}: those are the values two peers can compare, and a table `
				.. `default would be a fresh table on every read`
		)
	end
end

--[=[
	@within Types
	@function enum
	@param variants V -- a set: `{ primary = true, secondary = true }`
	@return Type<EnumPayload<V>>
	@error "enum variants must be a table" -- anything else was passed
	@error "a enum variant is named by a string key" -- a key that is not a string, as a list has
	@error "an enum needs at least one variant" -- an empty table
	@error "enum variant \"name\" must be set to true" -- a value other than `true`

	A closed set of names, encoded as an index in the enclosing bitfield. Two variants cost one
	bit; four cost two.

	```lua
	weapon = t.enum({ primary = true, secondary = true, melee = true }),
	-- payload type: "primary" | "secondary" | "melee"
	```

	:::note
	Variants are written as keys rather than as an array because Luau widens `{"a", "b"}` to
	`{string}`, which would throw away the literal types this exists to give you.
	:::
]=]
--[[
	Wire index is the position in the sorted name list, never table iteration order. ByteNet derives
	packet ids from iteration order and the failure mode is that everything decodes as the wrong
	thing, silently (`docs/WIRE-FORMAT.md` §3).
]]
function t.enum<V>(variants: V): Type<EnumPayload<V>>
	check(type(variants) == "table", "enum variants must be a table")

	local names = sortedKeys(variants :: any, "enum variant")
	check(#names > 0, "an enum needs at least one variant")

	for _, name in names do
		check((variants :: any)[name] == true, `enum variant "{name}" must be set to true`)
	end

	return descriptor({
		kind = "enum" :: Kind,
		variants = names,
	})
end

--[=[
	@within Types
	@function literal
	@param value V -- a string, a boolean or a number
	@return Type<V>
	@error "t.literal takes a string, a boolean or a number, got T" -- any other type, nil included
	@error "t.literal takes a finite number" -- NaN or an infinity

	One value, known to both sides, costing nothing on the wire.

	```lua
	version = t.literal("v3"),   -- payload type "v3"
	ready = t.literal(true),     -- payload type true
	```

	The writer refuses any other value, the reader hands the constant back, and a change never
	moves it. It is for versioning a payload, for a `t.union` branch that carries a name and
	nothing else, and for [Types.set], whose entries are literal `true`. A number literal's payload
	is `number`, because Luau has no number singletons; the value is still checked on the way out.
]=]
function t.literal<V>(value: V & (string | boolean | number)): Type<V>
	local kind = type(value)

	check(
		kind == "string" or kind == "boolean" or kind == "number",
		`t.literal takes a string, a boolean or a number, got {typeof(value)}`
	)
	check(
		kind ~= "number" or (value == value and value ~= math.huge and value ~= -math.huge),
		"t.literal takes a finite number; NaN and the infinities are not values two peers can agree on"
	)

	return descriptor({
		kind = "literal" :: Kind,
		literal = value,
	})
end

--[=[
	@within Types
	@function optional
	@param inner I -- a netweave type
	@param default D? -- what an absent value reads as; a number, a string, a boolean or an enum variant
	@return Type<OptionalPayload<I, D>>
	@error "optional needs a netweave type" -- `inner` was not built by this module
	@error "optional cannot wrap an optional" -- `inner` is itself a `t.optional`
	@error "t.optional's default …" -- the default is the wrong type for the field, not finite, outside its range, not whole on an integer, off a quantised field's step, the wrong length, not valid UTF-8 on a `utf8` field, not matching the field's pattern, or not a variant
	@error "t.optional takes a default only for a number, a string, a boolean or an enum, not a K" -- a default on any other kind of field

	A value that may be absent. Presence costs one bit in the enclosing bitfield, not a byte.

	```lua
	target = t.optional(t.u16),          -- payload number?, nil when absent
	speed = t.optional(t.u8, 16),        -- payload number, 16 when absent, and 16 is never sent
	```

	With a default the payload is the inner type alone: the reader hands the default back where
	the bit is clear, and the writer clears the bit for the default as well as for nil, so the
	common value costs a bit rather than its bytes. The default is part of the protocol — two peers
	declaring different ones disagree — and it is a primitive, because a table default would be a
	fresh table on every read and no two of them equal.

	:::caution
	**The default has to be a value the inner type accepts**, because an absent field reads as it:
	inside the range, on the step of a `t.quantized`, inside the length, matching the pattern or
	charset, valid UTF-8 where the string says so, one of the enum's variants. Anything else is
	refused here, at the declaration. The analyzer sees only that the default is the right *kind*
	of value, so these are load errors and not type errors.
	:::
]=]
function t.optional<I, D>(inner: I, default: D?): Type<OptionalPayload<I, D>>
	check(isType(inner), "optional needs a netweave type")
	check((inner :: any).kind ~= "optional", "optional cannot wrap an optional")

	if default == nil then
		return descriptor({
			kind = "optional" :: Kind,
			inner = inner,
		})
	end

	checkDefault(inner :: any, default)

	return descriptor({
		kind = "optional" :: Kind,
		inner = inner,
		default = default,
	})
end

--[=[
	@within Types
	@function array
	@param element E -- a netweave type
	@param min number? -- alone, an exact length
	@param max number?
	@return Type<ArrayPayload<E>>
	@error "array needs a netweave element type" -- `element` was not built by this module
	@error "t.array(t.optional(...)) needs an exact length" -- an optional element with no length, or with a range
	@error "array length was given a T, and a length is a number" -- a length that is not a number
	@error "array length N is negative" -- also what a NaN length gets
	@error "array length range has min A above max B" -- the two are the wrong way round
	@error "array length N exceeds 65535" -- past what the length prefix can say
	@error "array length A..B is not whole" -- a fractional length

	A list.

	```lua
	t.array(t.u8)            -- 0..65535, length-prefixed
	t.array(entity, 100)     -- exactly 100
	t.array(t.string, 0, 8)  -- at most 8
	```

	The exact form is what makes a schema statically sized, and a statically sized packet carries
	no length prefix at all — the framing guarantee costs it nothing.

	:::note
	An exact length of zero is a list that is always empty: it costs nothing on the wire, the
	writer takes `{}` and nothing else, and the reader hands back a new `{}`. Until the M6 audit
	that held only for an element with no flag bits; with a `t.boolean`, an enum, an optional or a
	union as the element the same declaration raised on every packet in both directions. It is
	still part of the protocol: two peers that disagree on what the empty list is a list *of*
	disagree in the hash.
	:::

	:::caution
	One refusal does not come from here. An array of varying length whose element can never cost
	anything on the wire — `t.string(0, 0)`, a single-variant enum, a list, map or set that can
	only be empty, a struct of those — is accepted here and refused later, when the schema is
	lowered for a channel ([Ir.lower]): such an array carries only its own length, and the count
	itself (`t.u16`) says that.
	:::
]=]
function t.array<E>(element: E, min: number?, max: number?): Type<ArrayPayload<E>>
	check(isType(element), "array needs a netweave element type")

	--[[
		`{ T? }` with no exact length has no length: `#` on a table with nils is a border, and Luau
		picks it from how the table was built — `{1, nil, 3}` as a literal is three, filled by
		assignment it is one. So `{1, 2, nil}` sent two and `{[2] = -5}` sent nothing, with no raise
		and no report (M4-1). With an exact length nothing is measured, every position is written;
		without one the honest spellings are a map keyed by index, or a struct.
	]]
	check(
		(element :: any).kind ~= "optional" or (min ~= nil and (max == nil or max == min)),
		`t.array(t.optional(...)) needs an exact length, because a list with holes has no length `
			.. `Luau agrees on. Give it one — t.array(t.optional(t.u8), 4) — or key the entries: `
			.. `t.map(t.u8, t.u8)`
	)

	--[[ Asked before the first comparison, which is where a string or a table used to fail in the
	     VM's words, "attempt to compare number <= string", with nothing naming `t.array` or the fix
	     — where `t.map` and `t.set` given the same argument had a sentence for it (M6 audit, DOC-5).
	     Strict mode refuses the call; a script that is not strict gets this. ]]
	local offender: any = if min ~= nil and type(min) ~= "number" then min else max

	check(
		offender == nil or type(offender) == "number",
		`array length was given a {typeof(offender)}, and a length is a number. Write `
			.. `t.array(element, 4) for exactly four, t.array(element, 0, 8) for at most eight, or `
			.. `leave it off`
	)

	local lower = min or 0
	local upper = max or (if min then min else MAX_LENGTH)

	check(lower >= 0, `array length {lower} is negative`)
	check(lower <= upper, `array length range has min {lower} above max {upper}`)
	check(upper <= MAX_LENGTH, `array length {upper} exceeds {MAX_LENGTH}`)

	--[[ A count is not a range through `ranged`, so it needs the same check separately.
	     `t.array(t.u8, 1.5)` lowered happily and then refused **every** length the game could send:
	     a channel declared, accepted, and unable to carry anything (M4 report). ]]
	check(
		lower % 1 == 0 and upper % 1 == 0,
		`array length {lower}..{upper} is not whole. A length is a count of elements, and a `
			.. `fractional one is a channel that refuses every list you can build`
	)

	return descriptor({
		kind = "array" :: Kind,
		element = element,
		min = lower,
		max = upper,
	})
end

--[=[
	@within Types
	@function map
	@param key K -- a netweave type the receiver can look a value up by
	@param value V -- a netweave type
	@param min number? -- alone, an exact entry count
	@param max number?
	@return Type<MapPayload<K, V>>
	@error "map needs a netweave key type" -- or "value type": one of the two was not built by this module
	@error "a map key is K, and a map key has to be something the receiver can look it up by" -- a key that is not a number, string, boolean, enum or instance
	@error "map entry count …" -- a count that is not a number, is negative, has its minimum above its maximum, passes 65535, or is not whole

	A dictionary: a count, then the entries as key/value pairs.

	```lua
	t.map(t.string(1, 16), t.u8)        -- 0..65535 entries
	t.map(t.u16, Item, 0, 32)           -- at most 32
	t.map(Slot, Item, 6)                -- exactly 6, and no count on the wire
	```

	The count range works as [Types.array]'s does: it narrows the count on the wire, a table outside
	it is refused when it is sent, and a peer claiming more entries than it allows is refused before
	one of them is read. The minimum is also held against the table that arrives, not only the
	count that was claimed: a peer that repeats a key, or sends an entry whose optional value is
	absent, is refused when what it built holds fewer entries than the minimum.

	:::caution
	A repeated key that leaves the table inside its range is not refused: the later pair wins. An
	honest sender only repeats one when two keys it holds apart are the same on the wire — a float
	stored as `f32`, two values inside one [Types.quantized] step — and with a minimum declared
	that table can then arrive one short and be refused. Key by a whole number, a string or an enum
	where the count matters.
	:::

	:::caution
	**Say how many.** A map with no range can hold 65535 entries, and the byte ceiling netweave
	derives for the channel — what a peer's claimed length is refused against — is that many
	entries' worth. `t.map(t.string(1, 16), t.u8)` derives 1,179,632 bytes; with `0, 32` it is 577.
	:::

	:::note
	A key that can only take a few values bounds the map without being asked: `t.boolean` names two
	entries, an enum one per variant, `t.u8(1, 10)` ten. netweave holds the count to that and derives
	the ceiling from it, whether or not a range is declared — the smaller of the two wins. Declaring
	the range as well is what makes the count itself narrower on the wire.
	:::

	:::caution
	Two refusals come later than this call, when the schema is lowered for a channel
	([Ir.lower]): a key and a value that together cost nothing on the wire, and a minimum count
	above the number of values the key can take. Both name `t.map` (or `t.set`) and both raise.
	:::
]=]
--[[
	**What can be a map key, and why the list is this short.**

	A key has to be a value the *receiver* can look one up by. That is a property of how the decoded
	value behaves as a table index, not of how it serialises:

	  * `number`, `string`, `boolean` and `enum` decode to primitives, and two equal ones are the
	    same key. Those work.
	  * `instance` decodes to the reference the sidecar carried, and reference identity is exactly
	    what a map keyed by an instance wants. That works too.
	  * `struct`, `array`, `map` and `buffer` decode to **fresh tables**. Two entries the sender
	    wrote with equal keys arrive as two distinct keys, and the game cannot look up either — it
	    would have to walk the map comparing contents, which is not a map.
	  * `optional` cannot be a key at all: a Lua table has no nil index. The presence bit it adds is
	    dead weight that only a hostile packet can clear, and when it did, the reader raised on
	    `result[nil]` — wire data reaching a Luau error, which is guarantee G4 (M4 report, finding 3).
	  * `vector2`, `vector3`, `color3` and `cframe` are refused for the same reason as tables, but the
	    reason is one this file must not have to know: whether two separately decoded datatypes are
	    the same table key depends on whether the runtime interns them. **A schema is not allowed to
	    depend on that**, so they are out here rather than out on some runtimes.

	A game that wants one of the refused kinds as a key has the same options either way: key by
	something primitive that names it — an id, a name, an enum — and put the rest in the value.
]]
local MAP_KEYS: { [string]: boolean } = {
	number = true,
	string = true,
	boolean = true,
	enum = true,
	instance = true,
}

--[[
	Does: reads the two optional count arguments of `t.map` and `t.set` the way `t.array` reads
	      its own — none is 0..65535, one is an exact count, two are a range — and returns the
	      lower bound, the upper bound, and the first thing wrong with them as a sentence, or
	      nil. `label` is "map" or "set", for the sentence
	Effects: none
	On error: never raises; the problem is the third return value, and the caller passes it to
	          `check`. The problems: a count that is not a number, a negative one, a minimum
	          above the maximum, one past 65535, one that is not whole (NaN is reported as not
	          whole). When the arguments are not numbers the two bounds returned are 0 and 65535
	          and mean nothing
	Requires: none; the caller must look at the third value before using the first two

	How many entries a map or a set may hold, from the two optional numbers its constructor takes.

	Neither took any until issue #3, so every one of them was 0..65535 whatever the game meant, and
	`Ir.ceiling` multiplied the entry by 65535 for want of anything better: a channel holding a map
	derived a byte ceiling no real payload approaches. The reading is `t.array`'s — one number is an
	exact count, two are a range, none is everything the count can express — because a second
	spelling of the same idea is a spelling to get wrong.

	Returns the first thing wrong with the range rather than raising it, so the caller's `check`
	stays the frame that reports. ~~`check` blames two levels up, and a raise from in here would
	name this file instead of the declaration.~~ `check` finds the declaration's frame itself since
	the M6 audit (DOC-6), so that reason is gone; the shape stays because both callers want the
	bounds as well as the verdict.
]]
local function entryRange(label: string, min: any, max: any): (number, number, string?)
	if (min ~= nil and type(min) ~= "number") or (max ~= nil and type(max) ~= "number") then
		local offender = if min ~= nil and type(min) ~= "number" then min else max

		return 0,
			MAX_LENGTH,
			`{label} entry count was given a {typeof(offender)}, and a count is a number. Write it as `
				.. `t.{label}(…, 0, 32) for at most 32 entries, or leave it off`
	end

	local lower: number = min or 0
	local upper: number = max or (if min then min else MAX_LENGTH)
	local problem: string? = nil

	if lower < 0 then
		problem = `{label} entry count {lower} is negative`
	elseif lower > upper then
		problem = `{label} entry count range has min {lower} above max {upper}`
	elseif upper > MAX_LENGTH then
		problem = `{label} entry count {upper} exceeds {MAX_LENGTH}`
	elseif lower % 1 ~= 0 or upper % 1 ~= 0 then
		problem = `{label} entry count {lower}..{upper} is not whole. A count is a number of entries, `
			.. `and a fractional one is a channel that refuses every table you can build`
	end

	return lower, upper, problem
end

function t.map<K, V>(key: K, value: V, min: number?, max: number?): Type<MapPayload<K, V>>
	check(isType(key), "map needs a netweave key type")
	check(isType(value), "map needs a netweave value type")

	local keyKind = (key :: any).kind

	check(
		MAP_KEYS[keyKind] == true,
		`a map key is {tostring(keyKind)}, and a map key has to be something the receiver can look `
			.. `it up by. Use t.u16, t.string(0, 32), t.boolean, an enum, or t.instance — a `
			.. `{tostring(keyKind)} decodes to a fresh value on the other side, so two entries the `
			.. `sender wrote with equal keys arrive as two keys nothing can index. Key by an id or a `
			.. `name and put the rest in the value.`
	)

	local lower, upper, problem = entryRange("map", min, max)
	check(problem == nil, problem or "")

	return descriptor({
		kind = "map" :: Kind,
		key = key,
		value = value,
		min = lower,
		max = upper,
	})
end

--[=[
	@within Types
	@function set
	@param element E -- a netweave type the receiver can look an entry up by; the same kinds [Types.map] takes as a key
	@param min number? -- alone, an exact entry count
	@param max number?
	@return Type<MapPayload<E, Type<true>>>
	@error "set needs a netweave element type" -- `element` was not built by this module
	@error "a set of K cannot be looked up on the other side" -- an element that is not a number, string, boolean, enum or instance
	@error "set entry count …" -- a count that is not a number, is negative, has its minimum above its maximum, passes 65535, or is not whole

	A set of values, carried as `{ [E]: true }`.

	```lua
	unlocked = t.set(t.string(1, 32)),         -- payload type { [string]: true }
	equipped = t.set(t.u16, 0, 8),             -- at most 8 entries
	```

	The count range is [Types.map]'s, and so is the reason to give one: without it the set can hold
	65535 entries and the channel's byte ceiling is derived from that. A set of an enum or of a small
	integer range is bounded by its element either way — `t.set(Slot)` holds one entry per variant.

	It is a [Types.map] whose value is [Types.literal] `true`, and that is not sugar: a
	`t.map(k, t.boolean)` spends a flag byte per entry on a bit that is always set, and a literal
	costs nothing, so a set is its count and its entries and no more. A change replaces the set
	whole, as it does a map.
]=]
function t.set<E>(element: E, min: number?, max: number?): Type<MapPayload<E, Type<true>>>
	check(isType(element), "set needs a netweave element type")

	local kind = (element :: any).kind

	--[[ The map's own check would refuse the same kinds, in the map's words; a set is what the
	     author wrote, so the refusal says so. ]]
	check(
		MAP_KEYS[kind] == true,
		`a set of {tostring(kind)} cannot be looked up on the other side: an entry that decodes to `
			.. `a fresh value is an entry nothing can find again. Use t.u16, t.string(0, 32), an enum `
			.. `or t.instance, and put the rest of the value in a map keyed by it.`
	)

	--[[ Checked here rather than left to the map's own check, for the same reason as the kind
	     above: the refusal names what the author wrote, at the line they wrote it. ]]
	local lower, upper, problem = entryRange("set", min, max)
	check(problem == nil, problem or "")

	return t.map(element, t.literal(true), lower, upper) :: any
end

--[=[
	@within Types
	@function struct
	@param fields F -- a table of netweave types
	@return Type<StructPayload<F>>
	@error "struct fields must be a table" -- anything else was passed
	@error "a struct field is named by a string key" -- a key that is not a string, as a list has
	@error "a struct needs at least one field" -- an empty table
	@error "struct field \"name\" is not a netweave type" -- a value this module did not build

	A record. The payload type is derived from the fields, so there is nothing to keep in sync.

	```lua
	local Entity = t.struct({
		id = t.u8,
		position = t.vector3,
		alive = t.boolean,
	})
	-- Type<{ id: number, position: Vector3, alive: boolean }>
	```

	:::caution
	The fields are copied and the copy frozen, so the table you passed is yours to change and
	changing it changes nothing. On the wire the fields go in sorted name order, not in the order
	they were written.
	:::
]=]
--[[
	Fields are encoded in sorted name order, not declaration order. Both peers build the same
	literal so hash order would usually agree, but "usually" is how ByteNet's id assignment behaves
	too, and sorting costs nothing at definition time.
]]
function t.struct<F>(fields: F): Type<StructPayload<F>>
	check(type(fields) == "table", "struct fields must be a table")

	local order = sortedKeys(fields :: any, "struct field")
	check(#order > 0, "a struct needs at least one field")

	for _, name in order do
		check(isType((fields :: any)[name]), `struct field "{name}" is not a netweave type`)
	end

	--[[ A copy, frozen. The caller's table was kept by reference, so swapping a field after the
	     declaration changed what a codec built later encoded and what the signature hashed — a
	     schema that is not what was declared, with no message (M4 report, finding 17; the same
	     in `t.union`). ]]
	return descriptor({
		kind = "struct" :: Kind,
		fields = table.freeze(table.clone(fields :: any)),
		order = order,
	})
end

--[=[
	@within Types
	@function union
	@param branches B -- branch name to schema
	@return Type<UnionPayload<B>>
	@error "union branches must be a table" -- anything else was passed
	@error "a union branch is named by a string key" -- a key that is not a string, as a list has
	@error "a union needs at least one branch" -- an empty table
	@error "union branch \"name\" is not a netweave type" -- a value this module did not build

	**One of several shapes, and the wire says which.**

	```lua
	local Action = t.union({
		move = t.struct({ x = t.u8, y = t.u8 }),
		attack = t.struct({ target = t.u16 }),
		wait = t.u8,
	})

	action:listen(function(ctx, value)
		if value.tag == "move" then
			print(value.value.x)     -- narrowed to the move branch
		end
	end)
	```

	The payload is `{ tag: "move", value: … } | { tag: "attack", value: … }`, so comparing `tag`
	against a literal narrows `value` with it.

	Two branches cost **one bit**, three or four cost two, and only the chosen branch's bytes are
	written. Branches fork the bit budget rather than summing it: a union of two structs each
	carrying three flags costs `1 + 3` bits, not `1 + 6` — Zap sums, so its variants consume separate
	bits even though only one can ever be present (`RESEARCH §3.9-Y`, `WIRE-FORMAT.md` §5).

	:::caution
	**This is what the "one optional field per case" pattern was standing in for**, and the
	difference is that the pattern cannot say *exactly one*. A struct of optionals lets a peer set
	two cases at once, or none, and every handler that reads it has to check for both — which is a
	check that gets written once and forgotten twice.
	:::

	:::note
	Adding, removing or renaming a branch changes the wire and the protocol hash, the same as adding
	an enum variant: the tag is a **position**, so a branch inserted in the middle renumbers the ones
	after it. Both peers redeploy together, which the handshake enforces rather than hopes for.
	:::
]=]
--[[
	Branches are encoded in sorted name order for the same reason struct fields and enum variants
	are: both peers evaluate the same literal, and "hash order usually agrees" is exactly how
	ByteNet's id assignment behaves.
]]
function t.union<B>(branches: B): Type<UnionPayload<B>>
	check(type(branches) == "table", "union branches must be a table")

	local names = sortedKeys(branches :: any, "union branch")
	check(#names > 0, "a union needs at least one branch")

	for _, name in names do
		check(isType((branches :: any)[name]), `union branch "{name}" is not a netweave type`)
	end

	return descriptor({
		kind = "union" :: Kind,
		variants = names,
		branches = table.freeze(table.clone(branches :: any)),
	})
end

return table.freeze(t)
