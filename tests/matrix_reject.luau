--!strict
-- netweave:expect 39

--[[
	The declaration matrix, the half analysis refuses (M6 audit, `M6-37`).

	The auditor wrote 130 declarations, one mistake each, and asked two questions of every one:
	does `lune run analyze` report it, and does it raise at load. The two layers disagreed on 78.
	That number is the point of this file and of `tests/matrix_runtime.luau` beside it: each row
	is written once, as a function, so the declaration the analyzer reads is the declaration the
	runtime half calls — and a layer that stops refusing a row, or starts, moves a count that is
	written down.

	Every row here must produce exactly one diagnostic, on the marked line. `refused` holds the
	rows load refuses too. `stricter` holds the ones it accepts: declarations only a type can see
	are wrong, and `matrix_runtime` says why for each.

	Row #119 is not here. A namespace holding a schema is reported by `ServerView` and by
	`ClientView`, two diagnostics on one line, so its analysis half is `tests/api_reject.luau`'s
	`_SchemaAsChannel` and its load half is in `matrix_runtime` through `any`.

	Never run by the Studio runner or by lune on its own: `matrix_runtime` requires it.
]]

local nw = require("../src/netweave")
local t = require("../src/types")

local allow = nw.policy(function()
	return function()
		return nw.allow()
	end
end)

local S = t.struct({ x = t.u8 })
local onlyY = nw.policy(function()
	return function(_ctx: nw.Ctx, _request: { y: string })
		return nw.allow()
	end
end)
local maybe: nw.Policy<any>? = nil
local held: { [any]: any } = {}

type Row = () -> any

--[[ Analysis refuses, and so does load. ]]
local refused: { [number]: Row } = {}

--[[ Analysis refuses, and load accepts. ]]
local stricter: { [number]: Row } = {}

-- ---------------------------------------------------------------------------------------------
-- the type vocabulary
-- ---------------------------------------------------------------------------------------------

refused[1] = function(): any
	return t.optional(t.optional(t.u8)) -- netweave:reject t.optional cannot wrap an optional: the inner type is already one, and one presence
end

refused[2] = function(): any
	return t.struct({}) -- netweave:reject a struct needs at least one field: t.struct({ id = t.u8 })
end

refused[3] = function(): any
	return t.enum({ [1] = true }) -- netweave:reject an enum variant is named by a string key, and this table has numbered entries
end

refused[4] = function(): any
	return t.struct({ [1] = t.u8 }) -- netweave:reject a struct field is named by a string key, and this table has numbered entries
end

refused[5] = function(): any
	return t.enum({ a = true, b = "yes" }) -- netweave:reject enum variant "b" must be set to true: t.enum({ b = true })
end

refused[6] = function(): any
	return t.enum({}) -- netweave:reject an enum needs at least one variant
end

refused[7] = function(): any
	return t.union({}) -- netweave:reject a union needs at least one branch
end

refused[8] = function(): any
	return t.u8(0, 10, 99) -- netweave:reject Function expects 2 arguments, but 3 are specified
end

refused[22] = function(): any
	return t.vector3(t.optional(t.u8)) -- netweave:reject exactly 'number', but got 'number?'
end

refused[28] = function(): any
	return t.instance("Sound", { descendantOf = "workspace" }) -- netweave:reject 'Instance?', but got 'string'
end

refused[30] = function(): any
	return t.map(t.optional(t.u8), t.u8) -- netweave:reject a map key is an optional, which is nil when absent, and nil cannot be a key at all
end

refused[31] = function(): any
	return t.map(S, t.u8) -- netweave:reject a map key is a struct, an array, a map or a union, which decodes to a fresh table
end

refused[32] = function(): any
	return t.map(t.buffer, t.u8) -- netweave:reject a map key is a buffer, which decodes to a fresh buffer on the other side
end

refused[33] = function(): any
	return t.map(t.array(t.u8), t.u8) -- netweave:reject a map key is a struct, an array, a map or a union, which decodes to a fresh table
end

refused[45] = function(): any
	return t.set(S) -- netweave:reject a set of this element cannot be looked up on the other side
end

refused[47] = function(): any
	return t.union({ [1] = t.u8 }) -- netweave:reject a union branch is named by a string key, and this table has numbered entries
end

refused[48] = function(): any
	return t.union({ a = t.u8, [1] = t.u8 }) -- netweave:reject a union branch is named by a string key, and this table has numbered entries
end

-- ---------------------------------------------------------------------------------------------
-- channel declarations
-- ---------------------------------------------------------------------------------------------

refused[78] = function(): any
	return nw.command({ data = S, rate = 20, authorize = true }) -- netweave:reject nw.command needs `authorize` to be a policy, and this is a boolean
end

refused[79] = function(): any
	return nw.command({ -- netweave:reject nw.command needs `authorize` to be a policy, and this is a function
		data = S,
		rate = 20,
		authorize = function()
			return nw.allow()
		end,
	})
end

refused[82] = function(): any
	return nw.command({ data = S, rate = 20, authorize = maybe }) -- netweave:reject nw.command needs `authorize` to be a policy, and this is one that may be nil
end

stricter[83] = function(): any
	return nw.command({ data = S, rate = 20, authorize = onlyY }) -- netweave:reject is a policy written for another payload: the check reads `request.y`
end

stricter[84] = function(): any
	return nw.command({ data = S, rate = 20, authorize = nw.all(allow, onlyY) }) -- netweave:reject is a policy written for another payload: the check reads `request.y`
end

refused[96] = function(): any
	return nw.command({ data = S, rate = 20, authorize = allow, unreliable = false }) -- netweave:reject nw.command forbids `unreliable`
end

refused[98] = function(): any
	return nw.query({ args = S, returns = t.optional(S), rate = 2, timeout = 5, authorize = allow }) -- netweave:reject nw.query cannot return an optional at the top level
end

refused[102] = function(): any
	return nw.state({ data = S, audience = { scope = "everyone" } }) -- netweave:reject `audience` must come from nw.audience: use nw.audience.everyone, nw.audience.owner,
end

refused[103] = function(): any
	return nw.state({ data = S, audience = { scope = "everyone", kind = "owner" } }) -- netweave:reject `audience` must come from nw.audience: use nw.audience.everyone, nw.audience.owner,
end

refused[104] = function(): any
	return nw.state({ data = S, audience = { scope = "everyone" :: "everyone", kind = "owner" :: "owner" } }) -- netweave:reject this `audience` says scope everyone and kind owner, and the two disagree
end

refused[105] = function(): any
	return nw.state({ data = S, audience = { scope = "nobody", kind = "everyone" } }) -- netweave:reject `audience` must come from nw.audience: use nw.audience.everyone, nw.audience.owner,
end

refused[109] = function(): any
	return nw.replicate({ subject = t.u16, data = S, audience = nw.audience.owner, store = {} }) -- netweave:reject nw.replicate needs `store` to be a store, and this has no `subjects()` and
end

refused[110] = function(): any
	return nw.replicate({ -- netweave:reject nw.replicate needs `store` to be a store, and this has no `subjects()` and
		subject = t.u16,
		data = S,
		audience = nw.audience.owner,
		store = { subjects = 1, read = 2 },
	})
end

refused[111] = function(): any
	return nw.replicate({ subject = S, data = S, audience = nw.audience.owner, store = nw.store.of(held) }) -- netweave:reject nw.replicate cannot key its values by this `subject`: it decodes to a fresh table
end

refused[112] = function(): any
	return nw.replicate({ -- netweave:reject nw.replicate cannot key its values by this `subject`: it decodes to a fresh table
		subject = t.array(t.u8, 2),
		data = S,
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end

refused[113] = function(): any
	return nw.replicate({ -- netweave:reject nw.replicate cannot key its values by this `subject`: it decodes to a fresh buffer
		subject = t.buffer(0, 4),
		data = S,
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end

refused[114] = function(): any
	return nw.replicate({ -- netweave:reject nw.replicate cannot key its values by this `subject`: it decodes to nil when it is
		subject = t.optional(t.u16),
		data = S,
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end

refused[115] = function(): any
	return nw.replicate({ -- netweave:reject nw.replicate cannot key its values by this `subject`: it decodes to a Roblox
		subject = t.vector3,
		data = S,
		audience = nw.audience.owner,
		store = nw.store.of(held),
	})
end

-- ---------------------------------------------------------------------------------------------
-- namespaces, policies, audiences, settings
-- ---------------------------------------------------------------------------------------------

refused[122] = function(): any
	return nw.namespace("m4", {}) -- netweave:reject this namespace declares no channels, so nothing about it can reach the wire
end

refused[123] = function(): any
	return nw.all() -- netweave:reject Function expects at least 1 argument
end

refused[124] = function(): any
	return nw.all(allow, 5) -- netweave:reject nw.all takes policies, and argument 2 is not one
end

refused[125] = function(): any
	return nw.policy(function() -- netweave:reject '(Ctx, T) -> Verdict', but got 'number'
		return 5
	end)
end

return { refused = refused, stricter = stricter }
