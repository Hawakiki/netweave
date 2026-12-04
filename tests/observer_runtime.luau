--!strict

--[[
	Rejection counters and the diagnostics snapshot, under lune.

		lune run tests/observer_runtime

	The sink deliberately goes quiet — three reports per channel and stage, then silence, because a
	default-on log whose failure mode is a refusal storm is an outage waiting for a bad client. The
	counters are what is left, and they are the only way to answer "is this channel refusing more
	than it was an hour ago", which is the question that separates a bug from an attack.
	`RESEARCH §3-G6` records that no surveyed library can answer it at all.

	So the counters must keep counting after the console has stopped talking. That is the assertion
	this file exists for; everything else here is about not being able to break them from outside.
]]

local Config = require("../src/api/Config")
local Observer = require("../src/api/Observer")

local failures = 0

local function fail(message: string)
	failures += 1
	print(`FAIL  {message}`)
end

local function check(name: string, condition: boolean)
	if not condition then
		fail(name)
	end
end

local function equals(name: string, actual: any, expected: any)
	if actual ~= expected then
		fail(`{name}: expected {tostring(expected)}, got {tostring(actual)}`)
	end
end

local attempt: (...any) -> ...any = pcall

local function refuses(name: string, fn: () -> ())
	if attempt(fn) then
		fail(`{name}: expected a refusal, got none`)
	end
end

local function quiet()
	Observer.setSink(function() end)
end

Config.reset()
Observer.reset()

-- ---------------------------------------------------------------------------------------------
-- Counting
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	equals("nothing has been refused yet", Observer.diagnostics().total, 0)

	Observer.emit("game.move", nil, "budget", "over rate", 12)
	Observer.emit("game.move", nil, "budget", "over rate", 8)
	Observer.emit("game.move", nil, "parse", "truncated", 4)
	Observer.emit("game.chat", nil, "authorize", "muted", 30)

	local seen = Observer.diagnostics()

	equals("four refusals in total", seen.total, 4)
	equals("two of them at one channel and stage", seen.channels["game.move"].budget.count, 2)
	equals("with their bytes added up", seen.channels["game.move"].budget.bytes, 20)
	equals("a second stage on the same channel counts apart", seen.channels["game.move"].parse.count, 1)
	equals("and a second channel apart again", seen.channels["game.chat"].authorize.count, 1)
	equals("a stage that never fired is absent", seen.channels["game.chat"].budget, nil)
	equals("so is a channel that never refused", seen.channels["game.jump"], nil)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The counters outlive the console
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	Config.reset()

	local printed = 0
	Observer.setSink(function()
		printed += 1
	end)

	Config.configure({ limits = { repeatsPerDiagnostic = 3 } })

	for _ = 1, 100 do
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end

	--[[ This is the whole file in two lines. The console said three things and stopped; the
	     counters know about all hundred. A library that only had the first would report a flood as
	     three lines and then look healthy. ]]
	equals("the console went quiet after three", printed, 3)
	equals("the counters did not", Observer.diagnostics().channels["game.move"].budget.count, 100)
	equals("and the bytes are all there", Observer.diagnostics().channels["game.move"].budget.bytes, 1000)

	Observer.reset()
	Config.reset()
end

do
	Observer.reset()

	local printed = 0
	local traced = 0

	Observer.setSink(function(line: string)
		printed += 1

		--[[ The traceback's text differs between lune and Roblox; what does not is that `error`
		     appends one and `warn` does not. ]]
		if string.find(line, "\n", 1, true) then
			traced += 1
		end
	end)

	Config.configure({ limits = { repeatsPerDiagnostic = 3 } })

	--[[
		And the same for a rule whose severity is `error`, which used to print and return before it
		reached any of that.

		Two stages default to `error` and both argued that the fiftieth report is worth as much as
		the first — true of the diagnostic, and irrelevant to the cost, because both are **wire**
		stages whose rate a peer chooses, and an `error` carries a `debug.traceback`. A client
		sending anything at all on a `state` id bought a stack walk and a console line per packet.
		Found by running the Studio suite, where one test's 2,000 refusals filled the output window;
		against the pre-fix code `printed` here is 2,000.
	]]
	for _ = 1, 2000 do
		Observer.emit("game.state", nil, "direction", "event is sent by the server", 10)
	end

	equals("an error-level rule goes quiet after three too", printed, 3)
	equals(
		"and the counters still have every one",
		Observer.diagnostics().channels["game.state"].direction.count,
		2000
	)
	equals("the traceback is what error keeps", traced, 3)

	Observer.reset()
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A silenced rule still counts
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	Config.reset()
	quiet()

	Config.configure({ rules = { budget = "off" } })

	Observer.emit("game.move", nil, "budget", "over rate", 10)

	--[[ `"off"` is a setting about output. If it reached the counters it would be a way to make a
	     channel's refusals *disappear* from a diagnostic screen, which is the one thing a severity
	     must never be able to do (`PLAN-M3` D-11). ]]
	equals("a rule set to off still counts", Observer.diagnostics().channels["game.move"].budget.count, 1)

	Observer.reset()
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer is beside the console, not instead of it
-- ---------------------------------------------------------------------------------------------

do
	--[[
		The tutorial said two things here that the code does not do, and nothing asserted either
		way (issue 13): that a policy's refusal is in the console by default, and that attaching an
		observer replaces the console output. A game
		reading the first waits for a line that never comes; a game reading the second attaches an
		observer to quieten a console that carries on.
	]]
	local function run(observing: boolean): (number, number)
		local printed = 0
		local observed = 0

		Observer.setSink(function()
			printed += 1
		end)

		if observing then
			Observer.observe(function()
				observed += 1
			end)
		end

		Observer.emit("game.equip", nil, "authorize", "slot 7 is past the 3 this player owns", 1)

		return printed, observed
	end

	Observer.reset()
	Config.reset()

	local printed, observed = run(true)

	equals("a policy's refusal prints nothing by default", printed, 0)
	equals("and reaches an observer all the same", observed, 1)
	equals("and is counted", Observer.diagnostics().channels["game.equip"].authorize.count, 1)

	Observer.reset()
	Config.configure({ rules = { authorize = "warn" } })

	printed, observed = run(false)

	equals("turned up to warn, it prints", printed, 1)

	Observer.reset()

	printed, observed = run(true)

	equals("an observer does not replace the console line", printed, 1)
	equals("it is called as well", observed, 1)

	Observer.reset()
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that throws does not stop the counting
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	local stop = Observer.observe(function()
		error("the observer blew up")
	end)

	local survived = attempt(function()
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end)

	check("an observer that throws does not reach the caller", survived == true)
	equals("and the refusal was still counted", Observer.diagnostics().channels["game.move"].budget.count, 1)

	stop()
	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that throws is said once, and stays attached (M6-41)
-- ---------------------------------------------------------------------------------------------

--[[
	The `xpcall` that keeps the batch safe dropped the error, so a game whose monitoring failed on
	every refusal heard nothing at all: no line, no report, no count (M6 audit DOC-12). Said the way
	a yield is, once per observer — a raise hurts nothing but the observer, so it is not detached,
	and its second raise is the same bug at a rate a peer chooses.
]]
do
	Observer.reset()

	local lines: { string } = {}

	Observer.setSink(function(line)
		table.insert(lines, line)
	end)

	local reasons: { string } = {}
	local raised = 0
	local behind = 0

	Observer.observe(function()
		raised += 1
		error("the observer blew up")
	end)

	Observer.observe(function(rejection)
		behind += 1

		if rejection.channel == "?" then
			table.insert(reasons, rejection.reason)
		end
	end)

	for _ = 1, 5 do
		Observer.emit("game.move", nil, "parse", "truncated", 4)
	end

	local unattributed = Observer.diagnostics().channels["?"]
	local tallied = if unattributed then unattributed.handler else nil

	equals("a raising observer is reported once", if tallied then tallied.count else 0, 1)
	equals("as zero bytes", if tallied then tallied.bytes else -1, 0)
	equals("and the observer behind it hears the report", #reasons, 1)
	check(
		"which says it raised and carries the error",
		reasons[1] ~= nil
			and string.find(reasons[1], "nw.observe callback raised", 1, true) ~= nil
			and string.find(reasons[1], "the observer blew up", 1, true) ~= nil
	)
	--[[ Five refusals, and the report of the raise: the raising observer is still attached and is
	     handed its own report too, which it raises on again without a second report. ]]
	equals("the raising observer is still called", raised, 6)
	equals("and so is the one behind it", behind, 6)

	local said = 0

	for _, line in lines do
		if string.find(line, "nw.observe callback raised", 1, true) then
			said += 1
		end
	end

	equals("the console says so once", said, 1)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that detaches itself does not take the next one with it
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	--[[
		"Warn once, then stop watching" is ordinary game code, and it used to cost the observer
		registered behind it a rejection: the remover did `table.remove` while `emit` was walking
		`1..count`, so the third shifted into the second's index — which the loop had already
		passed — and the last index read `nil`. `xpcall(nil, ...)` does not raise, so nothing said
		so. Found by an external review (M3 phase 9); before the fix `second` and `third` each saw
		one where they should each see two.
	]]
	local first = 0
	local second = 0
	local third = 0

	--[[ Annotated rather than inferred: the closure names it before the assignment, so without a
	     declared type the solver reads it as optional and refuses the call. ]]
	local stopFirst: () -> ()

	stopFirst = Observer.observe(function()
		first += 1
		stopFirst()
	end)

	local stopSecond = Observer.observe(function()
		second += 1
	end)

	local stopThird = Observer.observe(function()
		third += 1
	end)

	Observer.emit("game.move", nil, "budget", "over rate", 10)

	equals("the one that detached still saw the rejection it detached on", first, 1)
	equals("the one behind it saw it too", second, 1)
	equals("and so did the one behind that", third, 1)

	Observer.emit("game.move", nil, "budget", "over rate", 10)

	equals("the detached one is gone", first, 1)
	equals("the others carry on", second, 2)
	equals("both of them", third, 2)

	--[[ And the list really compacted rather than keeping a hole: removing the rest leaves nothing
	     for a third rejection to reach. ]]
	stopSecond()
	stopThird()

	Observer.emit("game.move", nil, "budget", "over rate", 10)

	equals("nothing is left watching", second + third, 4)
	equals("and every one of the three was still counted", Observer.diagnostics().total, 3)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that yields does not take the caller with it (PLAN-M6 D-16)
-- ---------------------------------------------------------------------------------------------

--[[ How many yields have been reported, and how many bytes they were counted as. Read through a
     function because before a first one there is no "?" channel to index. ]]
local function yieldsReported(): (number, number)
	local unattributed = Observer.diagnostics().channels["?"]
	local tallied = if unattributed then unattributed.handler else nil

	if tallied then
		return tallied.count, tallied.bytes
	end

	return 0, 0
end

--[[
	Every report below that could reach an observer that yields is made on a coroutine of its own,
	the way Roblox runs a remote callback, and never on this file's main thread. Under lune a main
	thread that parks ends the run there, with exit code 0 and no summary — so the defect these
	sections are about would pass by silencing the file that tests it. Measured, against the
	pre-fix code and before this helper existed: twelve FAIL lines, then nothing, `exit=0`.

	Answers whether the report came back: the thread ran, did not raise, and is not left parked.
]]
local function reportOn(channel: string, stage: Observer.Stage, reason: string, bytes: number): boolean
	local caller = coroutine.create(function()
		Observer.emit(channel, nil, stage, reason, bytes)
	end)

	local ran = coroutine.resume(caller)

	return ran and coroutine.status(caller) == "dead"
end

do
	Observer.reset()
	Config.reset()

	--[[
		`emit` is called from the middle of reading a batch, and the decoder's cursor is module
		state. An observer that yielded there — a datastore write, an HTTP post, `task.wait` — parked
		the caller with it, the next batch took the cursor, and the first resumed into the second's
		bytes under its own sender (M6 audit TRANSPORT-1, CODEC-1; `tests/transport_runtime.luau` has
		the two-player form). So an observer is never called on the thread that reports: `emit`
		comes back when one yields, detaches it, and says so once.

		Under lune there is no scheduler, so the parked thread is resumed by hand, the way Roblox
		would when whatever it waited on finished.

		Confirmed to fail on the pre-fix code, where `emit` was `xpcall(observer, report, record)` on
		the caller's thread: 36 assertions across this file, of which this section's first were

			FAIL  the report came back to its caller, which was not left parked: expected dead, got suspended
			FAIL  the observer behind the one that yielded was still called: expected 2, got 0
			FAIL  the yield was reported: expected 1, got 0
			FAIL  a second refusal does not call it: expected 1, got 2
	]]
	local lines: { string } = {}

	Observer.setSink(function(line: string)
		table.insert(lines, line)
	end)

	local seen: { string } = {}
	local reasons: { [string]: boolean } = {}

	Observer.observe(function(rejection)
		table.insert(seen, `{rejection.channel}@{rejection.stage}:{rejection.bytes}`)

		if rejection.stage == "handler" then
			reasons[rejection.reason] = true
		end
	end)

	local waited = 0
	local parked: thread? = nil
	local after: string? = nil

	--[[ A yield that is on the line below this comment, which the console line has to name. ]]
	local function waits(rejection: Observer.Rejection)
		waited += 1
		parked = coroutine.running()
		coroutine.yield()
		after = rejection.channel
	end

	Observer.observe(waits)

	local behind: { string } = {}

	Observer.observe(function(rejection)
		table.insert(behind, `{rejection.channel}@{rejection.stage}`)
	end)

	local caller = coroutine.create(function()
		Observer.emit("game.move", nil, "budget", "over rate", 12)
	end)

	local ran = coroutine.resume(caller)

	check("the report did not raise", ran)
	equals("the report came back to its caller, which was not left parked", coroutine.status(caller), "dead")
	equals("the observer that yields was called", waited, 1)
	check("on a thread that is not the caller's", parked ~= nil and parked ~= caller)
	equals("the observer behind the one that yielded was still called", #behind, 2)
	equals("with the refusal that was being reported", behind[1], "game.move@budget")
	equals("the yield was reported", (yieldsReported()), 1)
	equals("as nobody's bytes", select(2, yieldsReported()), 0)
	equals("to the observers that are left, after the refusal itself", seen[2], "?@handler:0")
	equals("and to the one behind", behind[2], "?@handler")
	equals("and the refusal is counted once, not twice", Observer.diagnostics().total, 2)

	--[[ The console line for it carries the parked thread's stack, which is the only place the game
	     can read which of its observers this was and where it waited. Two lines here: `budget` warns
	     and `handler` is an error by default. ]]
	equals("both were printed", #lines, 2)

	local printed = lines[2] or ""

	check("the yield's line says what happened", string.find(printed, "yielded", 1, true) ~= nil)
	check("names the fix", string.find(printed, "task.spawn", 1, true) ~= nil)
	check(
		"and carries the stack parked on the yield, not the reporter's",
		string.find(printed, "function waits", 1, true) ~= nil
	)

	--[[ Not called again: a second refusal reaches the other two and not the one that yielded. ]]
	check("a second refusal comes back too", reportOn("game.move", "budget", "over rate", 12))
	equals("a second refusal does not call it", waited, 1)
	equals("and still reaches the first observer", seen[3], "game.move@budget:12")
	equals("and the one behind", behind[3], "game.move@budget")
	equals("with no second report of the yield", (yieldsReported()), 1)

	--[[ What the observer was waiting on finishes. It reads the record it was handed, which is by
	     now a later rejection's — the caution on `Rejection` — and then its thread ends rather than
	     parking for a report that will never be given to it. ]]
	check("a third comes back", reportOn("game.chat", "parse", "truncated", 3))

	--[[ `waiting` and not `parked`: before the fix the thread it parked was the caller's, and that
	     one is resumed here all the same so the assertions below say what happened to it. ]]
	local waiting = parked or caller
	local resumed = coroutine.resume(waiting)

	check("the parked observer resumes without raising", resumed)
	equals("and reads the record as it is by then", after, "game.chat")
	equals("and its thread ends", coroutine.status(waiting), "dead")
	equals("without being called for anything in between", waited, 1)

	--[[ One reason for every report of its kind: two more observers that yield, two more reports,
	     and still one string (`CLAUDE.md` §9, "count it"). ]]
	for _ = 1, 2 do
		Observer.observe(function()
			coroutine.yield()
		end)
	end

	check("a report that two observers yield on comes back", reportOn("game.move", "budget", "over rate", 12))

	local distinct = 0

	for _ in reasons do
		distinct += 1
	end

	equals("three yields were reported in all", (yieldsReported()), 3)
	equals("with one reason between them", distinct, 1)

	Observer.reset()
	Config.reset()
end

do
	Observer.reset()
	quiet()

	--[[ The removal is a tombstone made while the walk is running, like the remover's own. An
	     observer that detaches itself and then yields is the two together, and the one behind it
	     must still be called exactly once for each report. ]]
	local stopFirst: () -> ()
	local first = 0

	stopFirst = Observer.observe(function()
		first += 1
		stopFirst()
		coroutine.yield()
	end)

	local second = 0

	Observer.observe(function(rejection)
		if rejection.stage == "budget" then
			second += 1
		end
	end)

	check("the report it yields on comes back", reportOn("game.move", "budget", "over rate", 10))
	check("and so does the next", reportOn("game.move", "budget", "over rate", 10))

	equals("an observer that detached itself and then yielded was called once", first, 1)
	equals("and the one behind it once per refusal", second, 2)
	equals("and the yield was still reported", (yieldsReported()), 1)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- An observer that does not yield costs nothing new
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	Config.reset()
	quiet()

	--[[
		The fix above is a thread, and the rejection path is the hot path: under a flood `emit` runs
		once per refused packet, at a rate the peer chooses. A thread made per report would be a
		thread that **differs** per report, so this counts the threads the observers ran on rather
		than weighing the heap (`CLAUDE.md` §9, "count it instead of weighing it").

		Not a regression test against the pre-fix code, which had no thread to count: it is checked
		against the fix done badly. With the runner made afresh for every call it printed

			FAIL  ten thousand reports to three observers ran on one thread: expected 1, got 30000
			FAIL  ten thousand more left the heap the size it was: expected 0, got 35242
			FAIL  an observer that raises does not cost the runner: expected 1, got 63000
			FAIL  an observer that yields costs one more thread, once: expected 2, got 66003
	]]
	local threads: { [thread]: boolean } = {}
	local distinct = 0
	local calls = 0

	local function note()
		calls += 1

		local running = coroutine.running()

		if not threads[running] then
			threads[running] = true
			distinct += 1
		end
	end

	Observer.observe(note)
	Observer.observe(note)
	Observer.observe(note)

	for _ = 1, 10000 do
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end

	equals("every observer was called for every report", calls, 30000)
	equals("ten thousand reports to three observers ran on one thread", distinct, 1)
	check("which is not the reporter's", not threads[coroutine.running()])

	--[[ And weighed, because here the weight is exact. A path that allocates nothing leaves the
	     heap the size it was to the byte, and there is no collector to wait on, since nothing gave
	     it work — so this is one run and no spread, unlike the measurements §9 warns about. Ten
	     thousand more, after the ones above made everything that is made once. The pre-fix code
	     measures the same zero, which is the claim: nothing new. With the runner made afresh per
	     call this line read thirty-five megabytes; the figure is in the comment above. `gcinfo` is
	     whole kilobytes, as in `bench/residue.luau`: one small table per report would be 160 of
	     them here. ]]
	local before = gcinfo()

	for _ = 1, 10000 do
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end

	equals("ten thousand more left the heap the size it was", gcinfo() - before, 0)

	--[[ An observer that raises costs no thread either: the raise is caught on the runner, which
	     parks as it would have. ]]
	Observer.observe(function()
		error("the observer blew up")
	end)

	for _ = 1, 1000 do
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end

	equals("an observer that raises does not cost the runner", distinct, 1)

	--[[ One that yields costs exactly one: the runner it parked is given up and replaced once, and
	     the replacement is reused from then on. ]]
	Observer.observe(function()
		coroutine.yield()
	end)

	local flood = coroutine.create(function()
		for _ = 1, 1000 do
			Observer.emit("game.move", nil, "budget", "over rate", 10)
		end
	end)

	check("a thousand reports behind an observer that yields do not raise", (coroutine.resume(flood)))
	equals("and all come back", coroutine.status(flood), "dead")
	equals("an observer that yields costs one more thread, once", distinct, 2)

	Observer.reset()
	Config.reset()
end

-- ---------------------------------------------------------------------------------------------
-- A report made from inside an observer does not take the record from the ones behind it
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	--[[
		An observer that does something netweave refuses — a send over a limit, a publish to somebody
		who is not a player — reports from inside its own call, and there is one record. The inner
		report refilled it and nothing put the outer one back, so every observer behind the first
		was handed the inner rejection twice and the outer one never (M4 report finding 13, open
		since; M6 audit TRANSPORT-9, API-11). Fixed with D-16 because the two meet: a report from
		inside an observer cannot run on the thread that observer is on, so nesting is on the fix's
		own path.

		Confirmed to fail on the pre-fix code:

			FAIL  and the outer one again once that returned: expected bank.withdraw@authorize:40, got chat.say@send:3
			FAIL  the second observer saw the outer rejection after the inner one: expected bank.withdraw@authorize:40, got chat.say@send:3
	]]
	local provoked = false
	local first: { string } = {}
	local second: { string } = {}
	local threads: { [thread]: boolean } = {}
	local distinct = 0

	local function note()
		local running = coroutine.running()

		if not threads[running] then
			threads[running] = true
			distinct += 1
		end
	end

	Observer.observe(function(rejection)
		note()
		table.insert(first, `{rejection.channel}@{rejection.stage}:{rejection.bytes}`)

		if rejection.stage == "authorize" and not provoked then
			provoked = true
			Observer.emit("chat.say", nil, "send", "over the unreliable limit", 3)

			--[[ And this observer's own record is the outer one again when the inner report
			     returns, which a copy taken before the call would have hidden. ]]
			table.insert(first, `{rejection.channel}@{rejection.stage}:{rejection.bytes}`)
		end
	end)

	Observer.observe(function(rejection)
		note()
		table.insert(second, `{rejection.channel}@{rejection.stage}:{rejection.bytes}`)
	end)

	Observer.emit("bank.withdraw", nil, "authorize", "holds 0", 40)

	equals("the first observer saw the outer rejection", first[1], "bank.withdraw@authorize:40")
	equals("then the one it provoked", first[2], "chat.say@send:3")
	equals("and the outer one again once that returned", first[3], "bank.withdraw@authorize:40")
	equals("the second observer saw the inner rejection", second[1], "chat.say@send:3")
	equals(
		"the second observer saw the outer rejection after the inner one",
		second[2],
		"bank.withdraw@authorize:40"
	)
	equals("each exactly once", #second, 2)
	equals("and both were counted", Observer.diagnostics().total, 2)

	--[[ A second thread, for the depth the inner report ran at — and no third, however often it
	     happens again. ]]
	equals("the inner report ran on a thread of its own", distinct, 2)

	for _ = 1, 1000 do
		provoked = false
		Observer.emit("bank.withdraw", nil, "authorize", "holds 0", 40)
	end

	equals("which is reused like the first", distinct, 2)

	Observer.reset()
end

do
	Observer.reset()
	quiet()

	--[[ The two together: an observer that yields on the report another observer provoked. The
	     inner report comes back to the observer that made it, that observer carries on, and the
	     outer report comes back to its caller — nobody is left parked but the one that asked to be. ]]
	local provoked = false
	local resumed = false
	local outer = 0
	local waited = 0

	Observer.observe(function(rejection)
		if rejection.stage == "authorize" then
			outer += 1

			if not provoked then
				provoked = true
				Observer.emit("chat.say", nil, "send", "over the unreliable limit", 3)
				resumed = true
			end
		end
	end)

	Observer.observe(function(rejection)
		if rejection.stage == "send" then
			waited += 1
			coroutine.yield()
		end
	end)

	local caller = coroutine.create(function()
		Observer.emit("bank.withdraw", nil, "authorize", "holds 0", 40)
	end)

	check("a yield inside a provoked report does not raise", (coroutine.resume(caller)))
	equals("and does not park the caller", coroutine.status(caller), "dead")
	check("nor the observer that provoked it", resumed)
	equals("which was called once for the outer refusal", outer, 1)
	equals("the one that yielded was called once", waited, 1)
	equals("and reported", (yieldsReported()), 1)

	provoked = false

	check("the next refusal comes back", reportOn("bank.withdraw", "authorize", "holds 0", 40))
	equals("and does not call the one that yielded for what it would have waited on", waited, 1)

	Observer.reset()
end

do
	Observer.reset()
	quiet()

	--[[ An observer that reports every time it is called is a game bug with no bottom. Nothing here
	     can make it right, and nothing here may raise or hang over it either: the VM refuses to
	     nest past its own limit, that comes back as a value, and the walk carries on. The same
	     bound the pre-fix code met through `xpcall`, by another route — a probe that found nothing. ]]
	local depth = 0
	local deepest = 0

	Observer.observe(function()
		depth += 1
		deepest = math.max(deepest, depth)
		Observer.emit("game.loop", nil, "send", "provoked from an observer", 1)
		depth -= 1
	end)

	local survived = attempt(function()
		Observer.emit("game.loop", nil, "send", "provoked from an observer", 1)
	end)

	check("an observer that always reports does not reach the caller as a raise", survived == true)
	check(`and stops at the VM's own limit, having nested {deepest} deep`, deepest > 1 and depth == 0)

	--[[ And the next report is an ordinary one. ]]
	local before = Observer.diagnostics().total
	local stood = attempt(function()
		Observer.emit("game.move", nil, "budget", "over rate", 10)
	end)

	check("the report after it does not raise", stood == true)
	check("and is counted", Observer.diagnostics().total > before)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- The snapshot is not a way back in
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	Observer.emit("game.move", nil, "budget", "over rate", 10)

	local taken = Observer.diagnostics()

	refuses("the snapshot is frozen", function()
		(taken :: any).total = 0
	end)

	refuses("so is the channel map", function()
		(taken.channels :: any)["game.move"] = nil
	end)

	refuses("and a channel's stages", function()
		(taken.channels["game.move"] :: any).budget = nil
	end)

	refuses("and a tally", function()
		(taken.channels["game.move"].budget :: any).count = 0
	end)

	equals("so the live counters are untouched", Observer.diagnostics().total, 1)

	--[[ A second snapshot is a second table. Handing the same frozen one back would make two
	     diagnostic screens share a moment, and the second would silently show the first's. ]]
	Observer.emit("game.move", nil, "budget", "over rate", 10)

	equals("the old snapshot still reads the old count", taken.channels["game.move"].budget.count, 1)
	equals("a new one reads the new", Observer.diagnostics().channels["game.move"].budget.count, 2)

	Observer.reset()
end

-- ---------------------------------------------------------------------------------------------
-- reset
-- ---------------------------------------------------------------------------------------------

do
	Observer.reset()
	quiet()

	local before = Observer.diagnostics().since

	Observer.emit("game.move", nil, "budget", "over rate", 10)
	equals("counted", Observer.diagnostics().total, 1)

	Observer.reset()
	quiet()

	equals("reset clears the total", Observer.diagnostics().total, 0)
	equals("and the channel it counted", Observer.diagnostics().channels["game.move"], nil)
	check("and moves the window forward", Observer.diagnostics().since >= before)
end

-- ---------------------------------------------------------------------------------------------

Observer.reset()
Config.reset()

if failures > 0 then
	error(`{failures} observer assertions failed`)
end

print("OK      observer_runtime")

return true
