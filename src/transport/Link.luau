--!strict
--!optimize 2

--[=[
	@class Link

	The two remotes, behind an interface.

	Everything above this line is plain Luau and runs under lune. `RemoteEvent`, `Players` and the
	rest of Roblox live below it, which is what lets the batch envelope, the fan-out and the
	dispatch be tested in-process instead of through a Studio round trip.

	Internal.
]=]

--[[
	Two remotes per side, one reliable and one unreliable, as every batching library surveyed does
	(`RESEARCH §3.7-E`). Not one per event: Zap creates a `RemoteEvent` per unreliable event and
	pays an instance for each, which buys nothing once packets carry a channel id anyway.
]]

--[[
	Services are looked up inside `roblox()` rather than at the top of the file. A module that
	reaches for `game` while loading cannot be *required* under lune at all, and `Outbound` needs
	this module for its type — so a top-level lookup here would take the whole transport out of the
	lune test suite to save one line.
]]
local Link = {}

local FOLDER_NAME = "NETWEAVE"
local RELIABLE_NAME = "NETWEAVE_RELIABLE"
local UNRELIABLE_NAME = "NETWEAVE_UNRELIABLE"
local WAIT_TIMEOUT = 30

--[[ The marker `Link.claim` leaves under the reliable remote, one name per side. Two names because
     the server's marker replicates to every client with the remote it sits under, and a client
     that read it as its own would refuse its first and only copy. ]]
local SERVER_ENDPOINT = "NETWEAVE_SERVER_ENDPOINT"
local CLIENT_ENDPOINT = "NETWEAVE_CLIENT_ENDPOINT"

--[[ What a remote call whose first argument was not a buffer is handed on as: an empty batch, which
     `Batch.read` refuses and reports, and no instances. One of each for every such call — shared,
     because a peer chooses the rate, and frozen, because nothing downstream may write either. A
     zero-length buffer has nothing in it to write. ]]
local NO_BATCH = buffer.create(0)
local NO_INSTANCES: { unknown } = table.freeze({} :: { unknown })

--[=[
	@within Link
	@function arguments
	@param packed any -- the first argument a remote call carried
	@param instances any -- the second
	@return buffer -- `packed` if it is a buffer, otherwise an empty one
	@return { unknown } -- `instances` if it is a table, otherwise an empty, frozen one
	@private

	What a remote call's two arguments are handed to the receive path as. Both are whatever the
	peer chose, so only their types are checked here, and the contents are the reader's to refuse.

	A call that carried no buffer is ~~dropped~~ handed on as an empty batch, which `Batch.read`
	refuses and reports against the peer that made it. Dropped, it was the one refusal on the receive
	path that neither `nw.observe` nor `nw.diagnostics` ever heard of: 8,000 calls, nothing counted
	(M6 audit TRANSPORT-15, DOC-8; `CLAUDE.md` §9, "nothing on the receive path is silent"). A
	function of its own, rather than inside the two handlers `receive` connects, so the suite can run
	it under lune.

	:::caution
	The empty buffer and the empty table are the same two objects for every such call, and the table
	is frozen: nothing downstream may write to either. Allocates nothing.
	:::
]=]
--[[ ~~A non-table second argument became a new empty table~~ It becomes the shared frozen one: a
     table per hostile call, at the rate the caller chooses, bought nothing the shared one does not. ]]
local function arguments(packed: any, instances: any): (buffer, { unknown })
	if type(packed) ~= "buffer" then
		return NO_BATCH, NO_INSTANCES
	end

	return packed, if type(instances) == "table" then instances else NO_INSTANCES
end

Link.arguments = arguments

--[=[
	@interface Link
	@within Link
	.send (reliable: boolean, destination: any, packed: buffer, instances: { Instance }) -> ()
	.sendAll (reliable: boolean, packed: buffer, instances: { Instance }) -> ()
	.receive ((packed: buffer, instances: { unknown }, sender: any?) -> ()) -> () -- wire data on the way in

	`destination` is the recipient on the server and ignored on the client, where there is only one
	place to send. `sendAll` is server-only; on the client it is the same as `send`.

	`sender` is the player on the server and nil on the client — the server does not need to be
	identified, and pretending it can be would invite a check that means nothing.
]=]
export type Link = {
	send: (reliable: boolean, destination: any, packed: buffer, instances: { Instance }) -> (),
	sendAll: (reliable: boolean, packed: buffer, instances: { Instance }) -> (),
	receive: ((packed: buffer, instances: { unknown }, sender: any?) -> ()) -> (),
}

--[[
	Does: returns the `NETWEAVE` folder under `ReplicatedStorage`. On the server it is found, or
	      created when missing; on a client it is waited for.
	Effects: on the server, may create one `Folder` and parent it to `ReplicatedStorage`. On a
	         client, yields the calling thread until the folder replicates, for up to
	         `WAIT_TIMEOUT` seconds.
	On error: on a client, raises "netweave remotes never replicated to the client" when the wait
	          times out. Outside Roblox, raises on the missing `game`. No wire data is involved.
	Requires: inside a running Roblox game; on a client, a thread that may yield.
]]
local function remoteFolder(): Folder
	local ReplicatedStorage = game:GetService("ReplicatedStorage")

	if game:GetService("RunService"):IsServer() then
		local existing = ReplicatedStorage:FindFirstChild(FOLDER_NAME)

		if existing then
			return existing :: Folder
		end

		local folder = Instance.new("Folder")
		folder.Name = FOLDER_NAME
		folder.Parent = ReplicatedStorage

		return folder
	end

	local folder = ReplicatedStorage:WaitForChild(FOLDER_NAME, WAIT_TIMEOUT) :: Folder
	assert(folder, "netweave remotes never replicated to the client")

	return folder
end

--[[
	Does: returns the remote called `name` inside `folder`. On the server it is found, or created —
	      an `UnreliableRemoteEvent` when `unreliable` is true, a `RemoteEvent` otherwise; on a
	      client it is waited for.
	Effects: on the server, may create one Instance and parent it to `folder`. On a client, yields
	         for up to `WAIT_TIMEOUT` seconds.
	On error: on a client, raises `netweave remote "<name>" never replicated` when the wait times
	          out. No wire data is involved.
	Requires: inside a running Roblox game; `folder` is what `remoteFolder` returned. On the
	          server an existing child of that name is returned whatever its class is.
]]
local function remote(folder: Folder, name: string, unreliable: boolean): any
	if game:GetService("RunService"):IsServer() then
		local existing = folder:FindFirstChild(name)

		if existing then
			return existing
		end

		local created = Instance.new(if unreliable then "UnreliableRemoteEvent" else "RemoteEvent")
		created.Name = name
		created.Parent = folder

		return created
	end

	local found = folder:WaitForChild(name, WAIT_TIMEOUT)
	assert(found, `netweave remote "{name}" never replicated`)

	return found
end

--[[
	Does: takes this side's one endpoint on the remotes, or reports that it is taken. The first call
	      on a side returns true; every later call on that side, from this copy of netweave or any
	      other, returns false.
	Effects: on the call that returns true, creates one `Folder`, not archivable, and parents it to
	         `reliable`. On the server that child replicates with the remote; on a client it is
	         that client's alone. Otherwise none. Nothing ever removes the marker.
	On error: none. No wire data is involved.
	Requires: inside a running Roblox game, in a serial phase; `reliable` is the reliable remote
	          `remote` returned, and `isServer` is what `RunService:IsServer()` answers.

	**Why the claim is an Instance under the remote, and what was weighed against it**
	(`PLAN-M6` D-19; M6 audit API-5).

	The "already installed" guard was `Transport`'s module-local, and a module-local is per copy of
	the module: a second copy of the package, a `Script` under an `Actor`, or a plugin requiring game
	modules in a playtest each load their own `Transport`, find nothing installed, and connect a
	second endpoint to the same two remotes — `remoteFolder` and `remote` above hand every caller on
	a server the Instances they find by name. Measured under lune with three module trees: the copy
	that declared nothing sealed an empty protocol (`0x811c9dc5`), answered the client's hello as a
	mismatch, and the client then refused every packet of the real endpoint — 0 of 10 events
	delivered against 10 of 10, with nothing reported on the server.

	So the question "is there an endpoint on these remotes already" has to be asked of something
	every copy on one side can see, and of nothing the other side can answer:

	  * **A module-local, `_G`, `shared`**: a module-local is per copy, which is the defect. The
	    two globals are per Luau VM, and an `Actor` runs its scripts in a VM of its own — recalled
	    from the engine's documentation, not measured here — so the copy under an `Actor` would
	    not see them.
	  * **An attribute on the folder or a remote**: every VM on a side sees it, but attributes are
	    saved with the Instance and cannot be marked otherwise, so a place saved while running
	    (`AssetService:SavePlaceAsync`) would start its next server already claimed and refuse its
	    only copy. And a client's attribute sits on an Instance the server replicates; whether a
	    later server-side attribute change replaces the client's is not something this file should
	    have to know.
	  * **A child Instance of the reliable remote** — taken. The DataModel is the one thing every
	    VM on a side shares; a child the server creates replicates like the remote does, and one a
	    client creates is that client's alone; `Archivable = false` keeps it out of a saved place
	    and out of a `Clone`. Under the remote and not beside it, so the folder still holds the two
	    remotes and nothing else, which `tests/roblox_runtime.luau` asserts.

	The check and the write are not atomic, and do not need to be: nothing between them yields, the
	serial phase runs one thread at a time across every VM, and parenting an Instance is not allowed
	in a parallel phase at all.

	**What the Studio half has to confirm**, because under lune the DataModel is a stand-in
	(`tests/editmode_runtime.luau`): that a second `ModuleScript` copy and a `Script` under an
	`Actor` each see the first copy's marker and raise at `require`; that a client's marker survives
	the server creating its own under the same remote; and that Play mode's ordinary single copy is
	not refused — `tests/roblox_runtime.luau`'s "requiring netweave in Roblox installs the
	transport" is that last one.
]]
local function claim(reliable: any, isServer: boolean): boolean
	local name = if isServer then SERVER_ENDPOINT else CLIENT_ENDPOINT

	if reliable:FindFirstChild(name) then
		return false
	end

	local marker = Instance.new("Folder")
	marker.Name = name
	marker.Archivable = false
	marker.Parent = reliable

	return true
end

--[=[
	@within Link
	@function roblox
	@return Link
	@return () -> boolean -- takes this side's one endpoint on these remotes; false when it is already taken

	Builds the real link. Creates the remotes on the server and waits for them on the client.

	Calling this outside Roblox fails, which is correct — a test wants a loopback link, not a
	pretend `RemoteEvent`.

	The second value is the claim [Driver.install] makes before it connects anything: the first call
	on a side returns true and leaves a marker under the reliable remote, and every later call on
	that side — through this link or another, **from this copy of netweave or any other** — returns
	false and changes nothing. A claim is never given back, because `receive` connects for good and
	the endpoint it stands for does not go away either. Building a link claims nothing by itself,
	so a second link beside the driver's is still legal; a second *endpoint* is not.

	@error "netweave remotes never replicated to the client" -- on a client, the folder did not arrive within 30 seconds
	@error "netweave remote \"...\" never replicated" -- on a client, one of the two remotes did not arrive within 30 seconds

	:::caution
	On a client it **yields**, up to 30 seconds for each of three waits, so requiring netweave there
	can yield. On the server it creates the folder and the remotes if they are missing. `send` and
	`sendAll` pass a raise from the engine straight through — `FireClient` on something that is not
	a `Player`, for one — and `receive` connects for good: there is no disconnect.
	:::
]=]
function Link.roblox(): (Link, () -> boolean)
	local folder = remoteFolder()
	local reliable = remote(folder, RELIABLE_NAME, false)
	local unreliable = remote(folder, UNRELIABLE_NAME, true)
	local isServer = game:GetService("RunService"):IsServer()

	local link: Link = {
		send = function(useReliable: boolean, destination: any, packed: buffer, instances: { Instance })
			local channel = if useReliable then reliable else unreliable

			if isServer then
				channel:FireClient(destination, packed, instances)
			else
				channel:FireServer(packed, instances)
			end
		end,

		sendAll = function(useReliable: boolean, packed: buffer, instances: { Instance })
			local channel = if useReliable then reliable else unreliable

			if isServer then
				channel:FireAllClients(packed, instances)
			else
				channel:FireServer(packed, instances)
			end
		end,

		--[[
			Does: connects `handler` to both remotes. From then on every arriving remote call ~~whose
			      first argument is a buffer~~ reaches it as `handler(packed, instances, sender)`:
			      `sender` is the player on the server and nil on a client, and `instances` is the
			      second argument when that is a table and ~~a new empty table~~ an empty, frozen one
			      otherwise. A call whose first argument is not a buffer arrives as an empty buffer
			      with that table — the same two objects every time — for the reader to refuse
			      (`Link.arguments`).
			Effects: two event connections, never disconnected; calling it twice delivers every
			         batch twice. Each arrival runs `handler` on the thread Roblox gives that
			         remote event.
			On error: none of its own. ~~A first argument that is not a buffer is dropped without a
			          word or a count~~ A first argument that is not a buffer is handed on as an
			          empty batch, which `Batch.read` reports — on the server that is a client
			          sending something netweave never sends. What `handler` raises is not caught
			          here.
			Requires: called once. This is the first code a hostile client's arguments reach: on
			          the server both are whatever the client chose, and only their types are
			          checked here — the contents of the buffer and of the table are not. `handler`
			          writes to neither: the pair a refused call is handed is shared and frozen.
		]]
		receive = function(handler: (packed: buffer, instances: { unknown }, sender: any?) -> ())
			if isServer then
				local function onServer(player: Player, packed: any, instances: any)
					--[[ Both arguments come from a client and are whatever it chose to send. A
					     wrong type here is a hostile peer, not a bug, so it is ~~dropped rather
					     than passed on to be discovered inside the decoder~~ checked before the
					     decoder sees it (`Link.arguments`). ]]
					local batch, carried = arguments(packed, instances)
					handler(batch, carried, player)
				end

				reliable.OnServerEvent:Connect(onServer)
				unreliable.OnServerEvent:Connect(onServer)
			else
				local function onClient(packed: any, instances: any)
					local batch, carried = arguments(packed, instances)
					handler(batch, carried, nil)
				end

				reliable.OnClientEvent:Connect(onClient)
				unreliable.OnClientEvent:Connect(onClient)
			end
		end,
	}

	return link, function(): boolean
		return claim(reliable, isServer)
	end
end

return Link
