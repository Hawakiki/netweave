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

local ORDER = { "edit", "pluginRun", "teamEdit", "server", "client" }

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

local function all()
	local process: any = require("@lune/process")

	local failed: { string } = {}

	for _, name in ORDER do
		--[[ Relative to the repository root, where every check in `scripts/check.ps1` runs from. ]]
		local result = process.exec("lune", { "run", "tests/editmode_runtime", name })

		if result.ok then
			print((string.gsub(result.stdout, "%s+$", "")))
		else
			table.insert(failed, name)
			print(`FAIL  scenario {name}`)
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
