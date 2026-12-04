--!strict

--[[
	What requiring netweave does to the DataModel it is required in, under lune.

		lune run tests/editmode_runtime

	Issue #15: the install guard was `typeof(game) == "Instance"`, Studio's Edit DataModel is one,
	and there the install took the client branch of `Link`, waited thirty seconds for a folder that
	nothing creates and then asserted. A test runner working in Edit mode could not require anything
	that imports netweave. Every lune suite was green throughout, because under lune there is no
	`game` at all, and the Studio suite runs in Play mode, where installing is correct.

	So this file builds the thing neither of them has: a `game` whose `typeof` is `"Instance"` and
	whose services answer the way a chosen Studio mode does. lune's `@lune/roblox` supplies a real
	`DataModel` with real services and a real `FindFirstChild`; what it lacks — `IsRunning`,
	`WaitForChild`, the signals — is added through `implementMethod` and `implementProperty`, and
	each addition counts its calls. That count is the assertion: "connects nothing and waits for
	nothing" is not a property to weigh, it is two counters that have to read zero (`CLAUDE.md` §9,
	count it instead of weighing it).

	**One scenario per process.** A require is cached, the guard runs once at require time, and
	`implementMethod` is global to the lune runtime, so a second scenario in the same process would
	be asserting against the first one's module. Run with no argument this file starts itself once
	per scenario and reports the ones that failed; with a scenario name it is that scenario.

	The scenarios are the guard's truth table, and the two that install are here for the reason
	`CLAUDE.md` §9 gives: a guard tested only by the cases it refuses passes just as well when it is
	`false`.

	**What a stand-in cannot say** is whether Studio really answers this way. `edit` is the issue's
	measurement (`IsRunning=false IsServer=false IsClient=true`, 2026-11-28). `pluginRun` is the
	issue's description of `RunService:Run()` from a plugin, and `teamEdit` — an Edit session with a
	`LocalPlayer` — is recalled, not measured. They are here because the guard is written to refuse
	them, and a guard is tested against what it claims.

	`WaitForChild` here answers at once with what `FindFirstChild` finds, where Roblox would yield.
	A function installed through `implementMethod` is called from native code and cannot yield
	across it, and nothing is lost: the pre-fix code reaches the same assert thirty seconds sooner,
	and the wait it would have made is in the count.
]]

--[[ Asked before anything below replaces `game`, and the reason the whole body sits in functions:
     in Studio this module has to load, return `true`, and touch no `@lune` path on the way. ]]
local ROBLOX = typeof(game) == "Instance"

type Scenario = {
	running: boolean,
	server: boolean,
	localPlayer: boolean,
	--[[ Whether the remotes already exist, as they do on a client by the time it can find them. ]]
	replicated: boolean,
	installs: boolean,
}

local SCENARIOS: { [string]: Scenario } = {
	--[[ Studio's Edit DataModel. The issue. ]]
	edit = { running = false, server = false, localPlayer = false, replicated = false, installs = false },
	--[[ A plugin called `RunService:Run()`: running, still a client, still nobody to talk to. ]]
	pluginRun = { running = true, server = false, localPlayer = false, replicated = false, installs = false },
	--[[ An Edit session that has a `LocalPlayer`. Not running is what refuses it. ]]
	teamEdit = { running = false, server = false, localPlayer = true, replicated = false, installs = false },
	--[[ Play's server half, Run, and a live server. ]]
	server = { running = true, server = true, localPlayer = false, replicated = false, installs = true },
	--[[ Play's client half, and a live client. ]]
	client = { running = true, server = false, localPlayer = true, replicated = true, installs = true },
}

--[[ `secondCopy` is not a row of the guard's truth table and has no `Scenario`: it is what a second
     copy of the package does to a DataModel the first has already installed in (`twoCopies`). ]]
local ORDER = { "edit", "pluginRun", "teamEdit", "server", "client", "secondCopy" }

local function scenario(name: string, shape: Scenario)
	local roblox: any = require("@lune/roblox")
	local luneTask: any = require("@lune/task")

	--[[ Before `game` exists, so the harness reads this process as lune — which it is. ]]
	local suite = require("./harness").suite(`editmode_runtime {name}`)
	local check, equals = suite.check, suite.equals

	local dataModel = roblox.Instance.new("DataModel")
	local ReplicatedStorage = dataModel:GetService("ReplicatedStorage")

	local waits = 0
	local connects: { [string]: number } = {}
	local connected = 0

	local function signal(label: string): any
		return {
			Connect = function(_self: any, _handler: any): any
				connects[label] = (connects[label] or 0) + 1
				connected += 1

				return { Disconnect = function() end }
			end,
		}
	end

	local function answer(class: string, method: string, value: boolean)
		roblox.implementMethod(class, method, function(): boolean
			return value
		end)
	end

	local function property(class: string, member: string, value: any)
		roblox.implementProperty(class, member, function(): any
			return value
		end)
	end

	answer("RunService", "IsRunning", shape.running)
	answer("RunService", "IsServer", shape.server)
	answer("RunService", "IsClient", not shape.server)
	answer("RunService", "IsStudio", true)
	answer("RunService", "IsEdit", not shape.running)

	roblox.implementMethod("Instance", "WaitForChild", function(self: any, child: string): any
		waits += 1

		return self:FindFirstChild(child)
	end)

	property("RunService", "PostSimulation", signal("PostSimulation"))
	property("Players", "PlayerRemoving", signal("PlayerRemoving"))

	--[[ Assigned, not implemented: `LocalPlayer` is a property lune already knows, and a getter
	     installed over a known property is never asked (measured — the `client` scenario read nil
	     and refused to install). ]]
	if shape.localPlayer then
		local Players = dataModel:GetService("Players")
		local player = roblox.Instance.new("Player")
		player.Parent = Players
		Players.LocalPlayer = player
	end

	for _, class in { "RemoteEvent", "UnreliableRemoteEvent" } do
		property(class, "OnServerEvent", signal("OnServerEvent"))
		property(class, "OnClientEvent", signal("OnClientEvent"))
	end

	if shape.replicated then
		local folder = roblox.Instance.new("Folder")
		folder.Name = "NETWEAVE"
		folder.Parent = ReplicatedStorage

		local reliable = roblox.Instance.new("RemoteEvent")
		reliable.Name = "NETWEAVE_RELIABLE"
		reliable.Parent = folder

		local unreliable = roblox.Instance.new("UnreliableRemoteEvent")
		unreliable.Name = "NETWEAVE_UNRELIABLE"
		unreliable.Parent = folder
	end

	--[[
		The globals a module inside Roblox finds without asking. A required module shares this
		environment under lune (measured: a module required after this line reads `typeof(game)` as
		`"Instance"`), which is the only reason the stand-in can reach `src/netweave.luau` without
		that file being written to take one.
	]]
	local environment = (getfenv :: any)(0)
	environment.game = dataModel
	environment.Instance = roblox.Instance
	environment.task = { spawn = luneTask.spawn }

	--[[
		Not a coroutine resumed once and checked for `dead`, which is how the issue words this test.
		lune's own `require` yields to its scheduler, so that coroutine is suspended after one
		resume whatever netweave does — measured: all five scenarios failed that check, the two
		that install included. Under this stand-in the only thing that would have yielded in Roblox
		is `WaitForChild`, and that is counted, so "returned without yielding" is `waits == 0`.
	]]
	local attempt: (...any) -> ...any = pcall
	local nw: any = nil

	local ok, problem = attempt(function()
		nw = require("../src/netweave")
	end)

	if not shape.installs then
		suite.failing()
	end

	check(`the require did not raise ({tostring(problem)})`, ok)

	if nw == nil then
		--[[ Everything below reads the module. The counts still say what the require did on its
		     way to failing, which is the evidence a red run is read for. ]]
		equals("WaitForChild calls before it failed", waits, 0)
		equals("Connect calls before it failed", connected, 0)
		suite.finish()

		return
	end

	local Transport = require("../src/api/Transport")
	local t = nw.types

	local ns: any = nw.namespace("editmode", {
		ping = nw.signal({ data = t.u8, rate = 4 }),
		blast = nw.event({ data = t.u8, audience = nw.audience.everyone }),
	})

	local folder = ReplicatedStorage:FindFirstChild("NETWEAVE")

	if shape.installs then
		check("a transport is installed", Transport.installed())
		check("the remote folder exists", folder ~= nil)
		equals("with the two remotes and nothing else", if folder then #folder:GetChildren() else 0, 2)
		equals("the flush is connected once", connects.PostSimulation, 1)

		if shape.server then
			equals("a server waits for nothing", waits, 0)
			equals("and listens on both remotes", connects.OnServerEvent, 2)
			equals("and for players leaving", connects.PlayerRemoving, 1)
			equals("and connects nothing else", connected, 4)
		else
			equals("a client waits for the folder and each remote", waits, 3)
			equals("and listens on both remotes", connects.OnClientEvent, 2)
			equals("and connects nothing else", connected, 3)
		end
	else
		check("no transport is installed", not Transport.installed())
		check("no NETWEAVE folder was created", folder == nil)
		equals("nothing was waited for", waits, 0)
		equals("nothing was connected", connected, 0)

		--[[ What a unit test in Edit mode is there to do still works: a handler attaches. ]]
		ns.server.ping:listen(function() end)
		equals("a handler attaches with no transport", type(ns.channels.ping.handler), "function")

		local sent, sendError = attempt(function()
			ns.client.ping:send(1)
		end)
		check("send raises", not sent)
		check(
			`and says none is installed ({tostring(sendError)})`,
			string.find(tostring(sendError), "send needs a transport, and none is installed", 1, true) ~= nil
		)
		check(
			"and names Edit mode, where this reader is",
			string.find(tostring(sendError), "Edit mode", 1, true) ~= nil
		)

		local cast, castError = attempt(function()
			ns.server.blast:broadcast(1)
		end)
		check("broadcast raises", not cast)
		check(
			"with the same message",
			string.find(tostring(castError), "broadcast needs a transport, and none is installed", 1, true)
				~= nil
		)
	end

	suite.finish()
end

--[[ Where `twoCopies` puts its copies of `src`, relative to the repository root this runs from. Not
     under `tests/` or `src/`, which the analyzer, stylua and selene walk; a require has to be
     relative under lune (measured: an absolute path is refused, "require path must start with a
     valid prefix"), so the system's temporary directory is not an option. Ignored by git, and
     removed at both ends of the scenario. ]]
local COPIES = ".editmode-copies"

--[[
	**A second copy of the package on one side is refused when it is required** (`PLAN-M6` D-19; M6
	audit API-5).

	The auditor's three-tree shape, on this file's stand-in remotes rather than on a hand-built
	link: `src` is the server's copy, and byte copies of it are a second server copy, the client's
	copy and a second client copy — separate module instances under lune, each with its own
	`Transport`, `Namespace` and `Buffer`, as a second `ModuleScript`, a `Script` under an `Actor` or
	a plugin is in Roblox. Every one is loaded by requiring its `netweave`, so what runs is
	`Driver.install` itself and not a rig assembled like it.

	Before the fix the guard was `Transport`'s module-local, so the second server copy installed:
	it connected to the same `OnServerEvent`, sealed a protocol of its own with nothing declared,
	and answered the client's hello as a mismatch. Measured on this scenario with the fix taken out:
	the client's listener received 0 of 10 events and the client refused 12 packets at `protocol`.

	So unlike the five scenarios above, the remotes here **work**: `FireServer` reaches every
	`OnServerEvent` connection with the player first, as one remote with two connections does, and
	`FireClient` and `FireAllClients` reach every `OnClientEvent` connection. One DataModel plays
	both ends, which Roblox never does — there the client is another DataModel and sees the
	server's marker only because it replicates. That is the reason the claim has a name per side,
	and this stand-in is the case that would refuse the client if it did not.

	**What a stand-in cannot say**: that Roblox hands a second copy the same remotes and shows it
	the first copy's marker, across a second `ModuleScript` and across an `Actor`'s VM. That is the
	Studio half (`src/transport/Link.luau`).
]]
local function twoCopies()
	local roblox: any = require("@lune/roblox")
	local luneTask: any = require("@lune/task")
	local fs: any = require("@lune/fs")

	local suite = require("./harness").suite("editmode_runtime secondCopy")
	local check, equals = suite.check, suite.equals

	if fs.isDir(COPIES) then
		fs.removeDir(COPIES)
	end

	fs.writeDir(COPIES)

	for _, copy in { "second", "client", "clientSecond", "afterUninstall" } do
		fs.writeDir(`{COPIES}/{copy}`)
		fs.copy("src", `{COPIES}/{copy}/src`)
	end

	local dataModel = roblox.Instance.new("DataModel")
	local ReplicatedStorage = dataModel:GetService("ReplicatedStorage")
	local Players = dataModel:GetService("Players")

	local player = roblox.Instance.new("Player")
	player.Name = "alice"
	player.Parent = Players

	--[[ Which end the DataModel answers as. It is asked only while a copy installs: the driver and
	     the link keep the answer they got, so turning it over afterwards moves nobody. ]]
	local asServer = true

	local handlers: { [string]: { (...any) -> () } } = {}

	local function signal(key: string): any
		return {
			Connect = function(_self: any, handler: (...any) -> ()): any
				local list = handlers[key] or {}
				handlers[key] = list
				table.insert(list, handler)

				return { Disconnect = function() end }
			end,
		}
	end

	local function connections(key: string): number
		return #(handlers[key] or {})
	end

	local function fire(key: string, ...: any)
		for _, handler in handlers[key] or {} do
			handler(...)
		end
	end

	roblox.implementMethod("RunService", "IsRunning", function(): boolean
		return true
	end)
	roblox.implementMethod("RunService", "IsServer", function(): boolean
		return asServer
	end)
	roblox.implementMethod("RunService", "IsClient", function(): boolean
		return not asServer
	end)
	roblox.implementMethod("RunService", "IsStudio", function(): boolean
		return true
	end)
	roblox.implementMethod("Instance", "WaitForChild", function(self: any, child: string): any
		return self:FindFirstChild(child)
	end)
	roblox.implementMethod("Players", "GetPlayers", function(): { any }
		return { player }
	end)

	roblox.implementProperty("RunService", "PostSimulation", function(): any
		return signal("PostSimulation")
	end)
	roblox.implementProperty("Players", "PlayerRemoving", function(): any
		return signal("PlayerRemoving")
	end)

	for _, class in { "RemoteEvent", "UnreliableRemoteEvent" } do
		roblox.implementProperty(class, "OnServerEvent", function(self: any): any
			return signal(`{self.Name}.OnServerEvent`)
		end)
		roblox.implementProperty(class, "OnClientEvent", function(self: any): any
			return signal(`{self.Name}.OnClientEvent`)
		end)

		--[[ One call, every connection: this is what makes a second endpoint a second answer. ]]
		roblox.implementMethod(class, "FireServer", function(self: any, ...: any)
			fire(`{self.Name}.OnServerEvent`, player, ...)
		end)
		roblox.implementMethod(class, "FireClient", function(self: any, _to: any, ...: any)
			fire(`{self.Name}.OnClientEvent`, ...)
		end)
		roblox.implementMethod(class, "FireAllClients", function(self: any, ...: any)
			fire(`{self.Name}.OnClientEvent`, ...)
		end)
	end

	local environment = (getfenv :: any)(0)
	environment.game = dataModel
	environment.Instance = roblox.Instance
	environment.task = { spawn = luneTask.spawn }

	local need: any = require

	--[[ A copy's `netweave`, or the reason its require raised. ]]
	local function load(root: string): (any, string?)
		local loaded: any = nil
		local ok, problem = pcall(function()
			loaded = need(`{root}/netweave`)
		end)

		return if ok then loaded else nil, if ok then nil else tostring(problem)
	end

	local function copyOf(name: string): string
		return `../{COPIES}/{name}/src`
	end

	-- The server's own copy -----------------------------------------------------------------------

	local main, mainProblem = load("../src")
	check(`the first copy on the server loads ({tostring(mainProblem)})`, main ~= nil)

	local folder = ReplicatedStorage:FindFirstChild("NETWEAVE")
	local reliable = if folder then folder:FindFirstChild("NETWEAVE_RELIABLE") else nil

	if main == nil or reliable == nil then
		suite.finish()

		return
	end

	check("and installs its transport", main.internal.transport.installed())
	equals("with one listener on the reliable remote", connections("NETWEAVE_RELIABLE.OnServerEvent"), 1)
	equals("and one flush", connections("PostSimulation"), 1)

	local marker = reliable:FindFirstChild("NETWEAVE_SERVER_ENDPOINT")
	check("it leaves the server's claim under the reliable remote", marker ~= nil)
	check("which a saved place would not carry", marker ~= nil and marker.Archivable == false)
	equals("and the folder still holds the two remotes and nothing else", #folder:GetChildren(), 2)

	-- The same copy, installed twice -----------------------------------------------------------------

	suite.failing()

	--[[ One copy and two installs is not two copies, and must not be told it is: the message names
	     the fix, and "remove the duplicate package" sends this reader looking for a package that
	     does not exist. The copy's own guard answers first, with the message it always had. ]]
	local Driver = need("../src/transport/Driver")
	local twice, twiceProblem = pcall(Driver.install)
	local again = tostring(twiceProblem)

	check("the same copy installing a second time is refused", not twice)
	check(
		`and is told a transport is already installed ({again})`,
		string.find(again, "a transport is already installed", 1, true) ~= nil
	)
	check("and is not told about another copy", string.find(again, "another copy", 1, true) == nil)
	equals("and connected nothing more", connections("NETWEAVE_RELIABLE.OnServerEvent"), 1)
	equals("nor to the frame", connections("PostSimulation"), 1)

	-- A second copy on the same side ----------------------------------------------------------------

	local second, secondProblem = load(copyOf("second"))
	local refusal = tostring(secondProblem)

	check("a second copy on the server raises when it is required", second == nil)
	check(
		`and says a copy is already running there ({refusal})`,
		string.find(refusal, "netweave is already running on this server", 1, true) ~= nil
	)
	check("and names the fix", string.find(refusal, "through the same ModuleScript", 1, true) ~= nil)
	--[[ Slashes either way: the source name is a path under lune, and Windows writes it its own. ]]
	local slashed = string.gsub(refusal, "\\", "/")
	check(
		"and names the copy that was refused",
		string.find(slashed, `{COPIES}/second/src/api/Transport`, 1, true) ~= nil
	)

	--[[ The point of raising first: a copy whose require failed must not be left listening. ]]
	equals("the refused copy connected to no remote", connections("NETWEAVE_RELIABLE.OnServerEvent"), 1)
	equals("nor to the unreliable one", connections("NETWEAVE_UNRELIABLE.OnServerEvent"), 1)
	equals("nor to the frame", connections("PostSimulation"), 1)
	equals("nor to players leaving", connections("PlayerRemoving"), 1)
	check("and installed no transport of its own", not need(`{copyOf("second")}/api/Transport`).installed())
	equals("and left no second marker", #reliable:GetChildren(), 1)

	-- The client -------------------------------------------------------------------------------------

	suite.passing()

	asServer = false
	Players.LocalPlayer = player

	local client, clientProblem = load(copyOf("client"))
	check(`the client's copy is not refused by the server's claim ({tostring(clientProblem)})`, client ~= nil)

	if client == nil then
		suite.finish()

		return
	end

	check("and installs its transport", client.internal.transport.installed())
	equals("with one listener on the reliable remote", connections("NETWEAVE_RELIABLE.OnClientEvent"), 1)
	check("under a claim of its own", reliable:FindFirstChild("NETWEAVE_CLIENT_ENDPOINT") ~= nil)

	-- The first copy keeps answering, and the client stays agreed ---------------------------------------

	suite.passing()

	for _, copy: any in { main, client } do
		copy.internal.observer.setSink(function() end)
	end

	--[[ The game's shared declaration module, as each side's own copy evaluates it. ]]
	local function declare(nw: any): any
		local t = nw.types

		return nw.namespace("game", {
			ping = nw.signal({ data = t.struct({ n = t.u8 }), rate = 1000 }),
			tick = nw.event({ data = t.struct({ n = t.u8 }), audience = nw.audience.everyone }),
		})
	end

	local onServer = declare(main)
	local onClient = declare(client)

	local pings, ticks = 0, 0

	onServer.server.ping:listen(function()
		pings += 1
	end)
	onClient.client.tick:listen(function()
		ticks += 1
	end)

	local refusedAtProtocol = 0
	local firstReason: string? = nil

	client.observe(function(rejection: any)
		if rejection.stage == "protocol" then
			refusedAtProtocol += 1
			firstReason = firstReason or rejection.reason
		end
	end)

	local function frame()
		fire("PostSimulation")
	end

	--[[ The client's first send: its hello, its digest and one packet. ]]
	onClient.client.ping:send({ n = 1 })
	frame()
	frame()
	frame()

	equals("the two ends agree on the protocol", client.protocol().hash, main.protocol().hash)
	equals("the first copy's handler received the client's packet", pings, 1)

	for index = 1, 10 do
		onServer.server.tick:broadcast({ n = index })
		frame()
	end

	frame()

	equals("ten events from the first copy reached the client's listener", ticks, 10)
	equals(`the client refused nothing at protocol ({tostring(firstReason)})`, refusedAtProtocol, 0)

	-- A second copy on the client ----------------------------------------------------------------------

	suite.failing()

	local clientSecond, clientSecondProblem = load(copyOf("clientSecond"))
	check("a second copy on the client raises too", clientSecond == nil)
	check(
		`and names the client ({tostring(clientSecondProblem)})`,
		string.find(tostring(clientSecondProblem), "netweave is already running on this client", 1, true)
			~= nil
	)
	equals("and connected to no remote", connections("NETWEAVE_RELIABLE.OnClientEvent"), 1)
	equals("nor to the frame", connections("PostSimulation"), 2)

	suite.passing()

	-- An uninstall gives nothing back that a second copy could take -------------------------------------

	local Transport = main.internal.transport
	local previous = Transport.peek()

	Transport.uninstall()

	suite.failing()

	--[[ A server copy again: the uninstall was the server's. ]]
	asServer = true

	local late, lateProblem = load(copyOf("afterUninstall"))
	check("a second copy is still refused after the first uninstalls its transport", late == nil)
	check(
		`because the first is still listening ({tostring(lateProblem)})`,
		string.find(tostring(lateProblem), "netweave is already running on this server", 1, true) ~= nil
	)
	equals("and it connected to no remote either", connections("NETWEAVE_RELIABLE.OnServerEvent"), 1)

	--[[ And the first copy building a second transport while its own is detached: still one copy,
	     so still not "another copy" — and not "call Transport.uninstall() first" either, which it
	     has just done. The fix for this reader is to put back the driver it took out. ]]
	local rebuilt, rebuiltProblem = pcall(Driver.install)
	local detached = tostring(rebuiltProblem)

	check("the first copy building a second transport after its uninstall is refused", not rebuilt)
	check(
		`and is told to put back the one it took out ({detached})`,
		string.find(detached, "Transport.install(previous)", 1, true) ~= nil
	)
	check("and is not told about another copy", string.find(detached, "another copy", 1, true) == nil)
	equals("and connected nothing more", connections("NETWEAVE_RELIABLE.OnServerEvent"), 1)

	suite.passing()

	local reinstalled, reinstallProblem = pcall(Transport.install, previous)
	check(
		`and the first copy installs again without being refused ({tostring(reinstallProblem)})`,
		reinstalled
	)

	onServer.server.tick:broadcast({ n = 11 })
	frame()
	frame()
	equals("and goes on reaching the client", ticks, 11)

	fs.removeDir(COPIES)

	suite.finish()

	--[[ lune writes a raise that left a required module to stderr and ends the process with 1,
	     whether or not the caller caught it (measured: a `pcall` around a require of a module that
	     raises, and nothing else, exits 1). Three of those are what this scenario is for, so having
	     passed `finish`, which raises on any failed assertion, it says how it ended itself. ]]
	local process: any = require("@lune/process")
	process.exit(0)
end

local function all()
	local process: any = require("@lune/process")

	local failed: { string } = {}

	for _, name in ORDER do
		--[[ Relative to the repository root, where every check in `scripts/check.ps1` runs from. ]]
		local result = process.exec("lune", { "run", "tests/editmode_runtime", name })

		--[[ Exit 0 is not "ran to its end": lune ends a process whose main thread yielded and was
		     never resumed with 0 and no word (measured, 0.10.5). A scenario's last act is `finish`,
		     so the line `finish` prints is the evidence, as it is for a step in `scripts/check.ps1`. ]]
		local ended = string.find(result.stdout, `OK      editmode_runtime {name} `, 1, true) ~= nil

		if result.ok and ended then
			print((string.gsub(result.stdout, "%s+$", "")))
		else
			table.insert(failed, name)
			print(
				`FAIL  scenario {name}{if result.ok then " (exit 0, without reaching its OK line)" else ""}`
			)
			print(result.stdout)
			print(result.stderr)
		end
	end

	if #failed > 0 then
		error(`{#failed} of {#ORDER} scenarios failed in editmode_runtime: {table.concat(failed, ", ")}`)
	end

	print(`OK      editmode_runtime — {#ORDER} scenarios, one process each`)
end

local function main()
	local process: any = require("@lune/process")
	local name: string? = process.args[1]

	if name == nil then
		all()

		return
	end

	if name == "secondCopy" then
		twoCopies()

		return
	end

	local shape = SCENARIOS[name]

	if shape == nil then
		error(`editmode_runtime has no scenario "{name}". Use one of: {table.concat(ORDER, ", ")}`)
	end

	scenario(name, shape)
end

if ROBLOX then
	--[[ The Studio runner requires every `*_runtime` module. There this one has nothing to build:
	     the DataModel is real, it is in Play mode, and `roblox_runtime` already asserts the half of
	     the guard Play mode can show — that requiring netweave installed the transport. ]]
	print("        skip: editmode_runtime builds a stand-in DataModel and runs under lune only")
else
	main()
end

return true
