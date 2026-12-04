--!strict
-- netweave:expect 2

--[[
	A replicated client listener is handed `nil` when a subject goes away, and the type has to say so.

	The runtime always did (`src/transport/Inbound.luau`, `call`) and tutorial step 6 documents it;
	the listener's type took the bare payload, so a handler that read a field analysed clean and
	raised `attempt to index nil` the first time a subject left the audience (issue #12). Each
	statement below must fail analysis, and `tests/api_ok.luau` holds the half that must pass.

	A file of its own rather than two more cases in `tests/api_reject.luau`: these are the only
	diagnostics here, so if `ClientView` ever stops reducing across the `require` and the listener
	becomes `any` (`CLAUDE.md` §6), this count goes to zero with nothing else to hide it behind.
]]

local nw = require("../src/netweave")
local t = require("../src/types")

local held: { [number]: { hp: number, gold: number } } = {}

local vault = nw.namespace("vault", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8, gold = t.u16 }),
		audience = nw.audience.owner,
		store = nw.store.of(held),
	}),
})

--[[ 1. Reading a field without the nil check. ]]
vault.client.inventory:listen(function(_subject, value)
	local _hp = value.hp -- netweave:reject could be nil
end)

local mirror = nw.namespace("mirror", {
	inventory = nw.replicate({
		subject = t.u16,
		data = t.struct({ hp = t.u8, gold = t.u16 }),
		audience = nw.audience.owner,
		store = nw.store.of(held),
	}),
})

--[[ 2. Annotating the value as the bare payload. The annotation would make every read inside
     type-check, so it is the handler itself that has to be refused. ]]
local function bare(_subject: number, _value: { hp: number, gold: number }) end

mirror.client.inventory:listen(bare) -- netweave:reject Expected the 2nd parameter to be a supertype of `nil`

return nil
