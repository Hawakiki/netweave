--!strict
--!optimize 2

--[[
	What the listener-less queue keeps when one sender floods it, and what it holds in memory.

		lune run bench/queue

	The M6 audit found the queue fair between old packets and new ones and not between senders: one
	ring per channel, a full one stepping over its oldest entry whoever sent it, so one client inside
	its declared rate left nothing of anybody else's for the listener that attached afterwards
	(TRANSPORT-5). The fix drops the oldest packet of the sender holding the most, and the audit's
	brief for it was that it trades memory per sender against fairness and has to be measured.

	So two tables. **Who is handed what**, for a queue of 256 with one sender flooding it: exact, and
	asserted, because it is the property. **What a queue holds**, in bytes, by how many senders put
	how many packets in it: the heap either side of filling eight of them, read fifteen times. The
	number printed is the **highest** reading, with how many of the fifteen came within one step
	of the instrument of it, and the lowest beside it: nothing is freed while a queue fills, so a
	collection that lands inside a reading can only lower it, and the readings that agree at the
	top are the ones no collection touched
	(`CLAUDE.md` §9, "a measurement is not a number until it survives re-running").

	There is no "before" column, because on the tree before the fix this script stops at its first
	table. The ring it replaced was two arrays of `queueCapacity` entries made with the queue: two
	times 256 sixteen-byte values, 8,192 bytes of slots from the first packet on, whatever it
	held. That is arithmetic, not a reading.
]]

local Batch = require("../src/transport/Batch")
local Buffer = require("../src/codec/Buffer")
local Channel = require("../src/api/Channel")
local Config = require("../src/api/Config")
local Inbound = require("../src/transport/Inbound")
local Observer = require("../src/api/Observer")
local Serdes = require("../src/codec/Serdes")
local t = require("../src/types")

Observer.reset()
Observer.setSink(function() end)

local function signalChannel(): any
	local fromClient, fromServer = Channel.directionOf("signal")

	return {
		id = 1,
		qualified = "bench.queued",
		class = "signal",
		--[[ A bare number, so what a queued packet holds is a number and the bytes below are the
		     queue's own: a struct would add the table each packet decodes into. ]]
		codec = Serdes.fromSchema(t.u8),
		fromClient = fromClient,
		fromServer = fromServer,
	}
end

local function endpointFor(channel: any): Inbound.Inbound
	return Inbound.new({
		resolve = function(_id: number): any
			return channel
		end,

		admit = function(): string?
			return nil
		end,

		isServer = true,
	})
end

local function batchOf(channel: any, packets: number): buffer
	Buffer.load(nil)

	for _ = 1, packets do
		Batch.writePacket(channel, 7)
	end

	return (Buffer.take())
end

-- ---------------------------------------------------------------------------------------------
-- Who is handed what
-- ---------------------------------------------------------------------------------------------

local capacity = Config.limitOf("queueCapacity")

print(`        a queue of {capacity}: quiet senders send one packet each, then one sender sends {capacity}`)
print("")

local kept: { [number]: number } = {}

for _, quiet in { 1, 2, 10, 100, 255 } do
	local channel = signalChannel()
	local inbound = endpointFor(channel)
	local flooder = { name = "flooder" }
	local reportedAgainstFlooder = 0
	local reports = 0

	local stop = Observer.observe(function(rejection)
		reports += 1

		if rejection.player == flooder then
			reportedAgainstFlooder += 1
		end
	end)

	local one = batchOf(channel, 1)

	for index = 1, quiet do
		inbound.receive(one, nil, { name = `quiet {index}` })
	end

	inbound.receive(batchOf(channel, capacity), nil, flooder)

	local handed = 0
	local toFlooder = 0

	channel.handler = function(ctx: any)
		handed += 1

		if ctx.player == flooder then
			toFlooder += 1
		end
	end

	inbound.drain(channel)
	stop()

	kept[quiet] = handed - toFlooder

	print(
		string.format(
			"        %3d quiet  the listener is handed %3d of theirs and %3d of the flooder's;"
				.. " %3d drops reported, %3d against the flooder",
			quiet,
			handed - toFlooder,
			toFlooder,
			reports,
			reportedAgainstFlooder
		)
	)

	if handed - toFlooder ~= quiet then
		error(`{quiet} quiet senders sent one packet each and the listener was handed {handed - toFlooder}`)
	end

	if reports ~= reportedAgainstFlooder then
		error(`{reports - reportedAgainstFlooder} drops were reported against a sender that lost nothing`)
	end
end

-- ---------------------------------------------------------------------------------------------
-- What it holds
-- ---------------------------------------------------------------------------------------------

print("")
local RUNS = 15

--[[ `gcinfo` is the heap in whole kilobytes — the analyzer deprecates `collectgarbage("count")` — so
     one queue is too small to read: this many are filled inside one reading, each on an endpoint
     of its own, and the reading is divided. Few, because the more that is allocated inside a
     reading the likelier a collection lands in it. ]]
local QUEUES = 8

local function fill(senders: number, each: number): number
	local channel = signalChannel()
	local packed = batchOf(channel, each)
	local players: { any } = table.create(senders)
	local endpoints: { Inbound.Inbound } = {}

	for index = 1, senders do
		players[index] = { name = index }
	end

	for index = 1, QUEUES do
		endpoints[index] = endpointFor(channel)
	end

	local before = gcinfo()

	for _, inbound in endpoints do
		for index = 1, senders do
			inbound.receive(packed, nil, players[index])
		end
	end

	local after = gcinfo()

	--[[ Read after the second reading, so every endpoint and what it holds is still reachable at
	     it. ]]
	endpoints[1].pooled()

	return (after - before) * 1024 / QUEUES
end

print(
	`        bytes one queue holds, by what filled it: the highest of {RUNS} readings, how many reached it,`
)
print("        and the lowest")
print("")

for _, case in { { 1, 1 }, { 1, 16 }, { 1, 256 }, { 16, 16 }, { 100, 2 }, { 256, 1 } } do
	local senders, each = case[1], case[2]
	local runs: { number } = {}

	for run = 1, RUNS do
		runs[run] = fill(senders, each)
	end

	table.sort(runs)

	local highest = runs[RUNS]
	local reached = 0

	--[[ Within one step: a whole kilobyte of `gcinfo`, shared between the queues of a reading. ]]
	for _, bytes in runs do
		if highest - bytes <= 1024 / QUEUES then
			reached += 1
		end
	end

	print(
		string.format(
			"        %3d senders x %3d packets  %7.0f bytes  (%d of %d; lowest %7.0f)  %5.0f a packet",
			senders,
			each,
			highest,
			reached,
			RUNS,
			runs[1],
			highest / (senders * each)
		)
	)

	--[[ One reading alone at the top is a reading, not a number. ]]
	if reached < 2 then
		error(`{senders} senders x {each}: no two of {RUNS} readings agree at the top; run it again`)
	end
end

Observer.setSink(nil)
Observer.reset()

print("")
print("OK      queue")

return true
