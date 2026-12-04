--!strict

--[[
	The client half of the live probe. See `live/Net.luau`.

	Sends `hover` every RenderStepped against a rate of 30, which is the mistake the pacer exists for,
	and a `ping` once a second. Prints one line every five seconds:

		[live client] 5s  sent hover 300 (paced 150)  ping 5  got whisper 5 (all mine)  scores 50 subjects, 2500 changes  markers 1200  refused: {}
		[live client]     beside 10, carried 2 of 5 (0 holding the wrong Part; 3 missing instance refusals)

	`paced` is `nw.diagnostics().paced` for the hover channel: how many sends the client held back to
	the declared rate rather than putting on the wire.

	And, for the skew probe (`live/Net.luau`, three players; not yet run):

		[live client]     skew: on the server's build; tell handed 690 (0 of them not 200)
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local nw = require(ReplicatedStorage.netweave.src.netweave)
local Live = require(ReplicatedStorage.LiveNet)

local live = Live.ns
local skew = Live.skew
local me = Players.LocalPlayer

--[[
	The skew probe's first half, and the first thing this client sends: thirty-two unreliable
	packets in one frame. The first of them is what makes netweave fire the hello — unless a batch
	from the server got here first and did — so these are fired directly behind it, on the other
	remote, which is the race being measured. Before any listener is attached and before anything
	can yield, so that nothing else is this client's first send.

	The two builds write the same field one byte wide; the values are chosen so the server can tell
	a packet that reached its handler from the stale build (an `i8` from -99 up reads as a `u8` from
	157) from an honest one (from 101).
]]
for index = 1, 32 do
	skew.client.early:send({ n = if Live.stale then index - 100 else index + 100 })
end

local told = 0
local toldWrong = 0

skew.client.tell:listen(function(value: any)
	told += 1

	if value.n ~= 200 then
		toldWrong += 1
	end
end)

local REPORT_EVERY = 5

local hoverSent = 0
local pingSent = 0
local whispersMine = 0
local whispersOthers = 0
local scoreChanges = 0
local scoreSubjects: { [number]: boolean } = {}
local markerPackets = 0
local refusals: { [string]: number } = {}

nw.observe(function(rejection)
	refusals[rejection.stage] = (refusals[rejection.stage] or 0) + 1
end)

live.client.whisper:listen(function(whisper)
	if whisper.to == me.UserId then
		whispersMine += 1
	else
		whispersOthers += 1
	end
end)

live.client.scores:listen(function(subject, value)
	if value ~= nil then
		scoreChanges += 1
		scoreSubjects[subject] = true
	else
		scoreSubjects[subject] = nil
	end
end)

local markerReliablePackets = 0
local perSecond: { string } = {}
local secondUnreliable = 0
local secondReliable = 0

live.client.marker:listen(function(_marker)
	markerPackets += 1
	secondUnreliable += 1
end)

live.client.markerReliable:listen(function(_marker)
	markerReliablePackets += 1
	secondReliable += 1
end)

--[[ Per second, so a burst-and-silence pattern shows as one rather than averaging away. ]]
task.spawn(function()
	while true do
		task.wait(1)
		table.insert(perSecond, `{secondUnreliable}/{secondReliable}`)
		secondUnreliable, secondReliable = 0, 0
	end
end)

--[[ `carried` and the two `beside` around it (see `live/Net.luau`). What is right is two `beside` a
     second without a gap, `carried` every other second, and one missing-instance refusal for each
     `carried` that did not arrive. ]]
local besideGot = 0
local carriedGot = 0
local carriedWrong = 0
local missingInstances = 0

live.client.beside:listen(function(_beside)
	besideGot += 1
end)

live.client.carried:listen(function(carried)
	carriedGot += 1

	if carried.part.Name ~= "Marker2" then
		carriedWrong += 1
	end
end)

nw.observe(function(rejection)
	if rejection.channel == "live.carried" and string.find(rejection.reason, "missing instance", 1, true) then
		missingInstances += 1
	end
end)

local frame = 0

RunService.RenderStepped:Connect(function()
	frame += 1
	hoverSent += 1
	live.client.hover:send({
		slot = frame % 8,
		x = math.sin(frame / 60) * 100,
		z = math.cos(frame / 60) * 100,
	})
end)

local seq = 0

task.spawn(function()
	while true do
		task.wait(1)
		seq += 1
		pingSent += 1
		live.client.ping:send({ seq = seq })
	end
end)

task.spawn(function()
	while true do
		task.wait(REPORT_EVERY)

		local paced = nw.diagnostics().paced["live.hover"] or 0
		local subjects = 0

		for _ in scoreSubjects do
			subjects += 1
		end

		local stages = {}

		for stage, count in refusals do
			table.insert(stages, `{stage}={count}`)
		end

		table.sort(stages)

		print(
			`[live client] {REPORT_EVERY}s  sent hover {hoverSent} (paced {paced} total)  ping {pingSent}  `
				.. `got whisper {whispersMine} mine, {whispersOthers} not mine  `
				.. `scores {subjects} subjects, {scoreChanges} changes  `
				.. `markers unreliable {markerPackets} / reliable {markerReliablePackets} `
				.. `(per second: {table.concat(perSecond, " ")})  `
				.. `refused: \{{table.concat(stages, ", ")}}`
		)

		print(
			`[live client]     beside {besideGot}, carried {carriedGot} of {REPORT_EVERY} `
				.. `({carriedWrong} holding the wrong Part; {missingInstances} missing instance refusals)`
		)

		--[[ Totals, not per window: the server tells for a client's first three seconds only. ]]
		print(
			`[live client]     skew: {if Live.stale then "ON THE STALE BUILD" else "on the server's build"}; `
				.. `tell handed {told} ({toldWrong} of them not 200)`
		)

		besideGot, carriedGot, carriedWrong, missingInstances = 0, 0, 0, 0
		hoverSent, pingSent, whispersMine, whispersOthers, scoreChanges = 0, 0, 0, 0, 0
		markerPackets, markerReliablePackets = 0, 0
		table.clear(perSecond)
		table.clear(refusals)
	end
end)
