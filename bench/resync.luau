--!strict
--!optimize 2

--[[
	What the reader rule of `PLAN-M6` D-18 costs, in asks, resends and bytes, on the real endpoints.

		lune run bench/resync

	D-18: an endpoint with no baseline for a subject refuses a change that does not carry every
	field, where it used to merge one that happened to carry every required field. The owner made
	that conditional on its cost being measured first — no more than one more ask and one more
	resend per refused patch, and nothing at all on a channel nobody gives up — and this is the
	measurement.

	The rig is two ends in one process with the real `Outbound`, `Inbound`, `Baseline` and `Tick`,
	in the order `Driver.install` runs a frame:

		server:  (asks arrive) serverIn.receive ; serverIn.tick ; tick ; serverOut.flush
		client:  (batches arrive) clientIn.receive ; clientIn.tick ; clientOut.flush

	with a latency in frames each way, and one hook: the next batch to reach the client can be cut
	in half, which is how a give-up is produced without reaching into either end.

	Two scenarios, each alone and with three frames of latency:

	- **a give-up with patches in flight behind it.** One give-up the server honours at once, then a
	  second inside the server's resync window — so its answer is deferred to the window's close —
	  and, while that answer is owed, five frames in which every subject moves its one required
	  field. Those patches reach a client holding nothing, and they are what the rule is about.
	- **a channel nobody gives up.** Every subject moving each frame, then one optional moving each
	  frame, then rest.

	Counted, not weighed (`CLAUDE.md` §9): every number is a counter over a deterministic run, so
	there is no spread to print. A resend is counted where the server acts on an ask
	(`Baseline.stale`), not where one is sent, because the server coalesces asks inside a window.

	**Three columns, and only the last is measured by this run.** `final` is this tree. `before` and
	`rule only` are quoted from the run of 2026-12-04, made with this scenario code against two other
	trees — a script cannot check one out:

		before      `a1c65e7`: no reader rule, and every refusal gives the channel up
		rule only   `a1c65e7` with `src/replication/Delta.luau` as D-18 leaves it and
		            `src/transport/Inbound.luau` untouched: the rule, with a refusal still costing
		            the channel

	Nothing here needs what D-18 added to `Inbound`, so either column can be measured again by
	running this file on that tree: its `final` column is then that tree's, and the assertions at the
	end are expected to fail there. That was done once, the day the numbers were taken — on each of
	the two trees every number this file measured was the number quoted for that tree below.

	The assertions are the owner's condition, in the stronger form the measurement allows: the
	in-flight scenario asks no more, is resent no more and moves no more bytes than before the rule,
	and never leaves the listener holding a value the server did not hold; the quiet channel costs
	exactly what it did.
]]

local Baseline = require("../src/replication/Baseline")
local Config = require("../src/api/Config")
local Inbound = require("../src/transport/Inbound")
local Namespace = require("../src/api/Namespace")
local Observer = require("../src/api/Observer")
local Outbound = require("../src/transport/Outbound")
local Recipients = require("../src/transport/Recipients")
local Tick = require("../src/replication/Tick")
local nw = require("../src/netweave")
local t = require("../src/types")

--[[ One row per phase, in this order. ]]
local MEASURES = {
	"asks",
	"resends honoured",
	"bytes down",
	"bytes up",
	"listener calls",
	"subject-frames behind",
	"of those, holding a value the server never held",
	"reports",
}

local ASKS, RESENDS, DOWN, UP, NEVER_HELD, REPORTS = 1, 2, 3, 4, 7, 8

type Row = { number }

type Thing = { n: number, tag: number?, mode: number?, extra: { a: number?, b: number? } }

type Sent = { packed: buffer, instances: { any }, at: number }

type Phase = { name: string, frames: number, row: Row, said: { string } }

--[[ Whether a listener's value is the server's. The two defaulted optionals are compared through
     their defaults, because a default is read on one side and never sent. ]]
local function same(got: Thing?, held: Thing?): boolean
	if got == nil or held == nil then
		return got == held
	end

	return got.n == held.n
		and got.tag == held.tag
		and (got.mode or 3) == (held.mode or 3)
		and got.extra.a == held.extra.a
		and (got.extra.b or 7) == (held.extra.b or 7)
end

--[[
	One scenario, start to finish, on endpoints of its own.

	A namespace of its own as well: a channel record cannot be declared twice, and the endpoints
	keep per-channel state that the next scenario must not inherit.
]]
local function run(subjects: number, delay: number, quiet: boolean): { Phase }
	Namespace.reset()
	Observer.reset()
	Observer.setSink(function() end)

	local world: { [number]: Thing } = {}

	local declared = Namespace.declare("resync", {
		things = nw.replicate({
			subject = t.u16,
			data = t.struct({
				n = t.u8,
				tag = t.optional(t.u8),
				mode = t.optional(t.u8, 3),
				extra = t.struct({ a = t.optional(t.u8), b = t.optional(t.u8, 7) }),
			}),
			audience = nw.audience.everyone,
			store = nw.store.of(world),
		}),
	})
	Namespace.seal()

	local alice = { Name = "alice" }

	local roster: Recipients.Roster = {
		all = function()
			return { alice }
		end,

		owner = function(): any?
			return nil
		end,

		within = function(_subject: any, _studs: number, out: { any }): number
			out[1] = alice
			return 1
		end,

		has = function(who: any): boolean
			return who == alice
		end,
	}

	local totals: Row = table.create(#MEASURES, 0)
	local said: { string } = {}
	local frames = 0
	local now = 0

	--[[ Copied out as it arrives: an observer is handed one record, overwritten by the next
	     report. ]]
	Observer.observe(function(rejection)
		totals[REPORTS] += 1
		table.insert(said, `@{rejection.stage}: {string.sub(rejection.reason, 1, 72)}`)
	end)

	local toClient: { Sent } = {}
	local toServer: { Sent } = {}

	local serverOut = Outbound.new({
		send = function(_reliable, _destination, packed, instances)
			totals[DOWN] += buffer.len(packed)
			table.insert(toClient, { packed = packed, instances = instances, at = now + delay })
		end,

		sendAll = function(_reliable, packed, instances)
			totals[DOWN] += buffer.len(packed)
			table.insert(toClient, { packed = packed, instances = instances, at = now + delay })
		end,

		receive = function() end,
	}, roster)

	local serverBaselines = Baseline.new(true)

	--[[ The real store with one question asked on the way past, and handed to the server's
	     `Inbound` alone: that is the only caller of `stale`, once for each ask it acts on. Through
	     `any` because the record's fields are `read`. ]]
	local counted = table.clone(serverBaselines) :: any

	counted.stale = function(who: any, channel: any)
		totals[RESENDS] += 1
		serverBaselines.stale(who, channel)
	end

	local serverIn = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = true,
		baselines = counted,
	})

	local tick = Tick.new({
		outbound = serverOut,
		baselines = serverBaselines,
		roster = roster,
		channels = Namespace.replicated,
	})

	--[[ A second `Outbound` in one process shares the outgoing buffer with the first, which is why
	     each is flushed before the other writes. ]]
	local clientOut = Outbound.new({
		send = function(_reliable, _destination, packed, instances)
			totals[UP] += buffer.len(packed)
			table.insert(toServer, { packed = packed, instances = instances, at = now + delay })
		end,

		sendAll = function() end,
		receive = function() end,
	}, roster)

	local clientIn = Inbound.new({
		resolve = Namespace.channelById,

		admit = function(): string?
			return nil
		end,

		isServer = false,
		baselines = Baseline.new(false),

		desynced = function(lost: any)
			totals[ASKS] += 1
			clientOut.resync(lost)
		end,
	})

	--[[ What the game on the client ended up with, built only from what its listener was handed. ]]
	local mirror: { [number]: Thing } = {}

	declared.channels.things.handler = function(subject: number, value: Thing)
		totals[5] += 1
		mirror[subject] = value
	end

	--[[ Every value the server has held for a subject, a frame at a time, so that a listener which
	     is merely behind can be told from one holding a value that never existed. ]]
	local history: { [number]: { Thing } } = {}

	--[[ Set to cut the next batch that reaches the client in half: a packet whose length runs past
	     the batch, which the client answers by giving the channel up. ]]
	local damage = false

	local function frame()
		now += 1
		frames += 1

		local arriving: { Sent } = {}
		local later: { Sent } = {}

		for _, sent in toServer do
			table.insert(if sent.at <= now then arriving else later, sent)
		end

		toServer = later

		for _, sent in arriving do
			serverIn.receive(sent.packed, sent.instances, alice)
		end

		serverIn.tick()
		tick()
		serverOut.flush()

		arriving = {}
		later = {}

		for _, sent in toClient do
			table.insert(if sent.at <= now then arriving else later, sent)
		end

		toClient = later

		for _, sent in arriving do
			local packed = sent.packed

			if damage then
				damage = false
				packed = buffer.create(buffer.len(sent.packed) // 2)
				buffer.copy(packed, 0, sent.packed, 0, buffer.len(packed))
			end

			clientIn.receive(packed, sent.instances, nil)
		end

		clientIn.tick()
		clientOut.flush()

		for id, held in world do
			local past = history[id]

			if not past then
				past = {}
				history[id] = past
			end

			table.insert(
				past,
				{ n = held.n, tag = held.tag, mode = held.mode, extra = table.clone(held.extra) }
			)

			local got = mirror[id]

			if not same(got, held) then
				totals[6] += 1

				local ever = false

				for _, was in past do
					if same(got, was) then
						ever = true
						break
					end
				end

				if got ~= nil and not ever then
					totals[NEVER_HELD] += 1
				end
			end
		end
	end

	local phases: { Phase } = {}
	local from: Row = table.clone(totals)
	local fromFrames, fromSaid = 0, 0

	local function close(name: string)
		local row: Row = {}

		for index = 1, #MEASURES do
			row[index] = totals[index] - from[index]
		end

		table.insert(phases, {
			name = name,
			frames = frames - fromFrames,
			row = row,
			said = table.move(said, fromSaid + 1, #said, 1, {}),
		})

		from = table.clone(totals)
		fromFrames, fromSaid = frames, #said
	end

	for id = 1, subjects do
		world[id] = { n = 1, tag = 9, mode = 5, extra = { a = 4, b = 8 } }
	end

	for _ = 1, 3 + 2 * delay do
		frame()
	end

	close("arrival")

	if quiet then
		for step = 1, 300 do
			for id = 1, subjects do
				world[id].n = step % 200
			end

			frame()
		end

		close("every subject moving n each frame")

		for step = 1, 300 do
			world[1 + step % subjects].tag = step % 200
			frame()
		end

		close("one subject moving an optional each frame")

		for _ = 1, 100 do
			frame()
		end

		close("at rest")
	else
		world[1].tag = 10
		damage = true
		frame()
		world[1].tag = 9

		for _ = 1, 2 + 2 * delay do
			frame()
		end

		close("a first give-up, which the server honours at once")

		world[1].tag = 10
		damage = true
		frame()
		world[1].tag = 9
		frame()

		--[[ The patches in flight: the answer to the second ask is owed and not yet sent. ]]
		for step = 1, 5 do
			for id = 1, subjects do
				world[id].n = 1 + step
			end

			frame()
		end

		for _ = 1, 60 + 4 * delay do
			frame()
		end

		close(
			"a second give-up inside the server's window, five frames of patches moving n behind it, then rest"
		)

		for _ = 1, 100 do
			frame()
		end

		close("at rest afterwards")
	end

	declared.channels.things.handler = nil
	Namespace.reset()
	Observer.reset()

	return phases
end

-- ---------------------------------------------------------------------------------------------
-- The two columns this run does not measure
-- ---------------------------------------------------------------------------------------------

type Case = {
	name: string,
	subjects: number,
	delay: number,
	quiet: boolean,
	before: { Row },
	ruleOnly: { Row },
}

local NOTHING: Row = { 0, 0, 0, 0, 0, 0, 0, 0 }

--[[
	Quoted, one row per phase in the order `run` closes them and one number per measure in the order
	of `MEASURES`. Measured on 2026-12-04 by this scenario code — the header says against which trees.
	The quiet channel has one table for both columns because every number in the two was the same.
]]
local QUIET_NOW: { Row } = {
	{ 0, 0, 111, 0, 10, 0, 0, 0 },
	{ 0, 0, 21229, 0, 2990, 0, 0, 0 },
	{ 0, 0, 2392, 0, 299, 0, 0, 0 },
	NOTHING,
}

local QUIET_LATE: { Row } = {
	{ 0, 0, 111, 0, 10, 30, 0, 0 },
	{ 0, 0, 21229, 0, 2960, 2990, 0, 0 },
	{ 0, 0, 2392, 0, 326, 911, 0, 0 },
	{ 0, 0, 0, 0, 3, 3, 0, 0 },
}

local CASES: { Case } = {
	{
		name = "a give-up with patches in flight behind it — 1 subject, no latency",
		subjects = 1,
		delay = 0,
		quiet = false,
		before = {
			{ 0, 0, 12, 0, 1, 0, 0, 0 },
			{ 1, 1, 20, 5, 1, 1, 0, 1 },
			{ 2, 1, 68, 10, 6, 26, 25, 4 },
			NOTHING,
		},
		ruleOnly = {
			{ 0, 0, 12, 0, 1, 0, 0, 0 },
			{ 1, 1, 20, 5, 1, 1, 0, 1 },
			{ 7, 1, 68, 35, 1, 26, 0, 14 },
			NOTHING,
		},
	},
	{
		name = "a give-up with patches in flight behind it — 10 subjects, no latency",
		subjects = 10,
		delay = 0,
		quiet = false,
		before = {
			{ 0, 0, 111, 0, 10, 0, 0, 0 },
			{ 1, 1, 119, 5, 10, 1, 0, 1 },
			{ 2, 1, 482, 10, 60, 251, 250, 4 },
			NOTHING,
		},
		ruleOnly = {
			{ 0, 0, 111, 0, 10, 0, 0, 0 },
			{ 1, 1, 119, 5, 10, 1, 0, 1 },
			{ 52, 1, 482, 215, 10, 251, 0, 104 },
			NOTHING,
		},
	},
	{
		name = "a give-up with patches in flight behind it — 1 subject, 3 frames of latency each way",
		subjects = 1,
		delay = 3,
		quiet = false,
		before = {
			{ 0, 0, 12, 0, 1, 3, 0, 0 },
			{ 2, 1, 28, 10, 0, 1, 0, 3 },
			{ 3, 1, 68, 15, 6, 28, 24, 6 },
			NOTHING,
		},
		ruleOnly = {
			{ 0, 0, 12, 0, 1, 3, 0, 0 },
			{ 2, 1, 28, 10, 0, 1, 0, 3 },
			{ 8, 1, 68, 40, 1, 28, 0, 16 },
			NOTHING,
		},
	},
	{
		name = "a give-up with patches in flight behind it — 10 subjects, 3 frames of latency each way",
		subjects = 10,
		delay = 3,
		quiet = false,
		before = {
			{ 0, 0, 111, 0, 10, 30, 0, 0 },
			{ 2, 1, 127, 10, 0, 1, 0, 3 },
			{ 3, 1, 482, 15, 64, 271, 240, 6 },
			NOTHING,
		},
		ruleOnly = {
			{ 0, 0, 111, 0, 10, 30, 0, 0 },
			{ 2, 1, 127, 10, 0, 1, 0, 3 },
			{ 53, 1, 482, 220, 14, 271, 0, 106 },
			NOTHING,
		},
	},
	{
		name = "a channel nobody gives up — 10 subjects, no latency",
		subjects = 10,
		delay = 0,
		quiet = true,
		before = QUIET_NOW,
		ruleOnly = QUIET_NOW,
	},
	{
		name = "a channel nobody gives up — 10 subjects, 3 frames of latency each way",
		subjects = 10,
		delay = 3,
		quiet = true,
		before = QUIET_LATE,
		ruleOnly = QUIET_LATE,
	},
}

-- ---------------------------------------------------------------------------------------------
-- The table
-- ---------------------------------------------------------------------------------------------

local failures = 0

local function expect(condition: boolean, message: string)
	if not condition then
		failures += 1
		print(`FAIL  {message}`)
	end
end

local function agree(left: Row, right: Row): boolean
	for index = 1, #MEASURES do
		if left[index] ~= right[index] then
			return false
		end
	end

	return true
end

print(
	`        resyncTicks = {Config.limitOf("resyncTicks")}; before and rule only are quoted, final is this run`
)

for _, case in CASES do
	local phases = run(case.subjects, case.delay, case.quiet)

	print("")
	print(`        {case.name}`)

	assert(
		#phases == #case.before and #phases == #case.ruleOnly,
		"a quoted column has to have a row for every phase"
	)

	for index, phase in phases do
		local before, ruleOnly, final = case.before[index], case.ruleOnly[index], phase.row

		print(`          {phase.name}, {phase.frames} frames`)

		if agree(before, ruleOnly) and agree(before, final) then
			local parts: { string } = {}

			for measure, label in MEASURES do
				parts[measure] = `{label} {final[measure]}`
			end

			print(`              the same in all three: {table.concat(parts, ", ")}`)
		else
			print(string.format("              %-48s %8s %11s %8s", "", "before", "rule only", "final"))

			for measure, label in MEASURES do
				print(
					string.format(
						"              %-48s %8d %11d %8d",
						label,
						before[measure],
						ruleOnly[measure],
						final[measure]
					)
				)
			end

			--[[ What the final column's reports were, in the order each was first said: the one
			     measure that rises is the refusals themselves, one per patch refused. ]]
			local counts: { [string]: number } = {}
			local order: { string } = {}

			for _, reason in phase.said do
				if not counts[reason] then
					counts[reason] = 0
					table.insert(order, reason)
				end

				counts[reason] += 1
			end

			for _, reason in order do
				print(`                  final, {counts[reason]} x {reason}`)
			end
		end

		-- -----------------------------------------------------------------------------------------
		-- The owner's condition
		-- -----------------------------------------------------------------------------------------

		local where = `{case.name}; {phase.name}`

		expect(
			final[NEVER_HELD] == 0,
			`{where}: the listener held a value the server never held for {final[NEVER_HELD]} subject-frames`
		)

		if case.quiet then
			--[[ "Any cost on a channel with no give-up": the same asks, resends, bytes each way
			     and reports as before the rule — and before the rule those were none but the bytes
			     down. ]]
			for _, measure in { ASKS, RESENDS, DOWN, UP, REPORTS } do
				expect(
					final[measure] == before[measure],
					`{where}: {MEASURES[measure]} was {before[measure]} before the rule and is {final[measure]}`
				)
			end
		else
			--[[ Stronger than the condition, which allowed one more ask and one more resend per
			     refused patch: with a refusal costing its subject the scenario asks less than it
			     did before the rule. A run that needs the allowance is a run to look at. ]]
			for _, measure in { ASKS, RESENDS, DOWN, UP } do
				expect(
					final[measure] <= before[measure],
					`{where}: {MEASURES[measure]} was {before[measure]} before the rule and is {final[measure]}`
				)
			end
		end
	end
end

if failures > 0 then
	error(`{failures} resync assertion(s) failed`)
end

print("")
print("OK      resync")

return true
