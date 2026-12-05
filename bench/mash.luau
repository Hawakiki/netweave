--!strict
--!optimize 2

--[[
	A weapon switch mashed by an honest player, declared as a `command` and as an `intent`.

		lune run bench/mash

	From a game: keys 1 and 2 equipped the primary and the secondary through a `command` with no delay
	on the client, and pressing them fast filled the channel's budget. A `command` is not paced — every
	packet is a packet — so each press over the bucket is refused at `budget` on the server, and the
	refusals read like an attack. An equipped slot is a value of which only the newest matters, which is
	what an `intent` is: the client paces it and the server is told the newest at the declared rate.

	Both rungs press the same keys at the same times, 1 and 2 in turn, twelve presses a second for two
	seconds, then nothing for a second, against `rate = 5` (so `burst = 5`). What reaches the server goes
	through the server's own `Budget.admit`, so "refused" is what `nw.observe` would have reported, and
	"the server's slot" is the newest value admitted. The clock is injected, so the numbers are
	deterministic and there is no spread to print. `docs/tutorial/mistakes.md` §2 quotes this file.
]]

local Budget = require("../src/transport/Budget")
local Channel = require("../src/api/Channel")
local Observer = require("../src/api/Observer")
local Pacer = require("../src/transport/Pacer")
local Policy = require("../src/api/Policy")
local t = require("../src/types")

local RATE = 5
local FPS = 60
local PRESSES_PER_SECOND = 12
local MASHING_SECONDS = 2
local QUIET_SECONDS = 1

local anyone = Policy.policy(function()
	return function()
		return Policy.allow()
	end
end)

local data = t.struct({ slot = t.u8 })
local asCommand = Channel.command({ data = data, rate = RATE, authorize = anyone })
local asIntent = Channel.intent({ data = data, rate = RATE })

--[[ Through `any`: a channel record's fields are `read`, and this file stands in for the namespace
     that would have assigned them (`PLAN-M5` phase 3). ]]
local commandRecord = asCommand :: any
local intentRecord = asIntent :: any
commandRecord.qualified = "bench.equipCommand"
intentRecord.qualified = "bench.equipIntent"

local player = { name = "player" }

local FRAMES_PER_PRESS = FPS // PRESSES_PER_SECOND
local MASHING_FRAMES = MASHING_SECONDS * FPS
local ALL_FRAMES = (MASHING_SECONDS + QUIET_SECONDS) * FPS

type Result = { pressed: number, onWire: number, refused: number, chosen: number, serverSlot: number }

local function rung(channel: any, paced: boolean): Result
	local at = 0
	local clock = function()
		return at
	end

	local server = Budget.new(clock)
	local result: Result = { pressed = 0, onWire = 0, refused = 0, chosen = 0, serverSlot = 0 }

	local function push(_channel: any, value: any)
		result.onWire += 1

		if server.admit(channel, player, 0) == nil then
			result.serverSlot = value.slot
		else
			result.refused += 1
		end
	end

	local pacer = Pacer.new(push, clock)

	for frame = 1, ALL_FRAMES do
		at = frame / FPS

		if frame <= MASHING_FRAMES and frame % FRAMES_PER_PRESS == 0 then
			result.pressed += 1
			--[[ 1, 2, 1, 2 …: the key the player pressed last is the slot they meant. ]]
			result.chosen = if result.pressed % 2 == 1 then 1 else 2

			if paced then
				pacer.send(channel, { slot = result.chosen })
			else
				push(channel, { slot = result.chosen })
			end
		end

		if paced then
			pacer.tick()
		end
	end

	Observer.reset()
	return result
end

local function show(name: string, result: Result)
	print(
		string.format(
			"        %-8s  pressed %3d  on the wire %3d  refused at budget %3d  chose %d, the server has %d",
			name,
			result.pressed,
			result.onWire,
			result.refused,
			result.chosen,
			result.serverSlot
		)
	)
end

print(
	`        1 and 2 in turn, {PRESSES_PER_SECOND} presses a second for {MASHING_SECONDS} seconds, `
		.. `then {QUIET_SECONDS} quiet, against rate = {RATE}`
)
print("")

local command = rung(asCommand, false)
local intent = rung(asIntent, true)

show("command", command)
show("intent", intent)

if command.refused == 0 then
	error(
		"the command rung was refused nothing, so mistakes.md §2 describes nothing; check the rate and the presses"
	)
end

if intent.refused ~= 0 then
	error(`the intent rung was refused {intent.refused} times; the pacer disagrees with the server's bucket`)
end

if intent.serverSlot ~= intent.chosen then
	error(
		`the intent rung left the server on slot {intent.serverSlot} where the player chose {intent.chosen}`
	)
end

print("OK      mash")

return true
