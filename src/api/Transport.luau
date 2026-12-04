--!strict
--!optimize 2

--[=[
	@class Transport

	The seam between the declaration surface and the thing that actually moves bytes.

	M1 defined what a channel *is*: its schema, its budget, its audience, its policy, its wire id.
	M2 defined what happens when you send on one — batching, flush scheduling, budget enforcement,
	audience evaluation, intent coalescing — and M4 added replication. This module is where that
	second half attaches.
]=]

--[[
	Written as a hole rather than as a stub that pretends to work.

	A `send` that silently did nothing would make the M1 test suite pass and every M1 integration
	fail in a way that looks like packet loss. Raising names the milestone instead, so the failure
	says what is missing rather than leaving it to be inferred from a game that does not respond.

	This is a programmer error — the game called `send` in a build with no transport — so raising
	is correct. It is not wire data, and G4 is not in play.
]]

local Transport = {}

--[=[
	@interface Driver
	@within Transport
	.send (channel: any, value: any) -> ()
	.publish (channel: any, subject: any, value: any) -> ()
	.broadcast (channel: any, value: any) -> ()
	.invoke (channel: any, args: any) -> (any?, string?)
	.dispatch (channel: any, handler: any) -> () -- called when a handler is attached

	What M2 installs. Every method receives the channel record, so the driver reads the rate,
	audience, policy and codec off the declaration rather than being told them again.
]=]
export type Driver = {
	send: (channel: any, value: any) -> (),
	publish: (channel: any, subject: any, value: any) -> (),
	broadcast: (channel: any, value: any) -> (),
	invoke: (channel: any, args: any) -> (any?, string?),
	dispatch: (channel: any, handler: any) -> (),
}

local driver: Driver? = nil

--[[ One text, raised from two places: `Transport.install` finding a driver already there, and
     `Transport.repeated` when the second install is a whole `Driver.install`. The same mistake seen
     from either end, so the same words (`tools/messages` follows one local). ]]
local ALREADY_INSTALLED = "a transport is already installed. Requiring netweave installs it once, from "
	.. "src/netweave.luau, and a second install would leave half the channels writing "
	.. "into a buffer the other half never flushes. If this is a test swapping the "
	.. "transport out, call Transport.uninstall() first."

--[=[
	@within Transport
	@function duplicate
	@param side "server" | "client" -- which side of the remotes already has an endpoint
	@private

	Refuses a second endpoint on one side. It always raises.

	Called by [Driver.install] when the link's claim answers that this side of the remotes is taken, and
	before that install has built or connected anything — so the copy that raises never listens on
	the remotes and never answers a peer. The raise leaves `Driver.install`, and with it the
	`require` of this copy of netweave.

	@error "netweave is already running on this ..." -- always; this copy of netweave is the second on its side
]=]
--[[
	**The guard that a second copy cannot see is `driver` above, and this is the one it can.**

	`Transport.install` refuses a second install, and its `driver` is a module-local: a second copy
	of the package has its own, finds it nil, and installs. On a server that copy connects to the
	same `OnServerEvent`, seals a protocol of its own, and answers every client's hello as a
	mismatch, after which the client drops everything the real endpoint sends (M6 audit API-5; the
	measurement is in `src/transport/Link.luau`, with what the claim is made of and why).

	Raised rather than left without a transport (`PLAN-M6` D-19). A second copy that loaded quietly
	would declare channels that send into a hole and listen for nothing, and say so nowhere — the
	failure this file's first comment is about.

	The message lives here and not in `Link` or `Driver` because `tools/messages` reads every
	`error(` under `src/api/` for a fix, and this is one a game's author has to act on. Level 0:
	there is no line of theirs to blame — the mistake is a second `ModuleScript`, and
	`debug.info(1, "s")` names the one this is.

	Reached only by a copy that does not hold the claim. A copy that does — one `Driver.install`
	called twice — is answered by `Transport.repeated` before the claim is asked, since the claim
	cannot tell the two apart and this message would name the wrong cause.

	`Transport.uninstall` does **not** give the claim back, and that is deliberate: uninstalling
	swaps what `send` reaches, for a test, and disconnects nothing (`Link.roblox`'s `receive`
	connects for good). A claim freed there would let a second copy connect beside handlers that
	are still listening, which is the defect. Installing again from the same copy never asks the
	claim, so the suite's uninstall-and-put-back cycle is not refused.
]]
function Transport.duplicate(side: "server" | "client"): never
	error(
		`netweave is already running on this {side}: another copy of the package installed its `
			.. `transport on the same remotes, and this one — {debug.info(1, "s")} — would be a second `
			.. `endpoint on them, answering every peer with a protocol of its own. A side takes one `
			.. `copy. Require all of this {side}'s scripts through the same ModuleScript: remove the `
			.. `duplicate package (a dependency that carries its own netweave, a second version in a `
			.. `package index), and do not require netweave from a Script under an Actor or from a `
			.. `plugin during a playtest — hand that code the values it needs instead.`,
		0
	)
end

--[=[
	@within Transport
	@function install
	@param installed Driver
	@private

	Attaches the transport. Called once, by M2.

	This guard sees only this copy of the module. What stops a second copy of netweave is
	[Transport.duplicate], which [Driver.install] reaches before it connects anything.

	@error "a transport is already installed ..." -- one is installed and [Transport.uninstall] was not called first
]=]
function Transport.install(installed: Driver)
	if driver ~= nil then
		error(ALREADY_INSTALLED, 2)
	end

	driver = installed
end

--[=[
	@within Transport
	@function repeated
	@private

	Refuses a second `Driver.install` from **this** copy of netweave. It always raises.

	Called by [Driver.install] first of all, before it finds the remotes, when this copy has already
	built a transport or has one installed. It is the copy's own guard, and it answers before the
	claim on the remotes is asked, because the claim cannot tell this copy from another one: asked
	second, it told a single copy to go and remove a duplicate package that does not exist.

	@error "a transport is already installed ..." -- one is installed: the same text [Transport.install] raises
	@error "this copy of netweave already built its transport ..." -- none is installed, because [Transport.uninstall] took out the one `Driver.install` built; that one is still connected to the remotes
]=]
--[[
	Two messages because there are two readers, and the fix differs.

	With a driver installed, the old words are right as they stand. With none — a test called
	`Transport.uninstall()` and then `Driver.install()` to get a transport back — "call
	Transport.uninstall() first" is what they just did, and it would send them round again. What
	that reader has to hear is that the first transport is still listening (`Link.roblox`'s
	`receive` never disconnects), that a second one beside it would hand every batch to both, and
	that the way back is the driver they took out.

	Level 3: the line to blame is the one that called `Driver.install`, not the line in it that
	called this.
]]
function Transport.repeated(): never
	if driver ~= nil then
		error(ALREADY_INSTALLED, 3)
	end

	error(
		"this copy of netweave already built its transport, and Transport.uninstall() detached it "
			.. "without disconnecting it: it is still listening on the remotes, so a second one "
			.. "beside it would receive every batch as well. Keep what Transport.peek() returned "
			.. "before the uninstall and put it back with Transport.install(previous) instead of "
			.. "calling Driver.install() again.",
		3
	)
end

--[=[
	@within Transport
	@function installed
	@return boolean

	Whether anything can actually be sent yet.
]=]
function Transport.installed(): boolean
	return driver ~= nil
end

--[=[
	@within Transport
	@function driver
	@param operation string -- what was attempted, for the message
	@return Driver
	@private

	@error "<operation> needs a transport, and none is installed ..." -- nothing is installed: Edit mode, lune, or a test that has not installed one. Raised at level 3, so the caller of the function that asked is the one blamed
]=]
function Transport.driver(operation: string): Driver
	local installed = driver

	if not installed then
		error(
			--[[ The message named unfinished milestones until M3 phase 7, which was true when it was
			     written and became a lie the moment the transport landed. What is left is the one
			     case that can still reach here: netweave required somewhere `game` does not exist.

			     ~~That was the one case.~~ Studio's Edit mode is the second since issue #15: `game`
			     exists there and nothing is running, so "inside Roblox installs it" told the one
			     reader who could see this message something false. ]]
			`{operation} needs a transport, and none is installed. Requiring netweave in a running `
				.. `game — Play, Run or a live server — installs it; in Studio's Edit mode, and `
				.. `outside Roblox under lune or a plain Luau host, there are no remotes to install, `
				.. `so a channel can be declared, its schema exercised and its handlers attached, and `
				.. `nothing crosses the wire. In a test, install a loopback with `
				.. `Transport.install(...).`,
			3
		)
	end

	return installed
end

--[=[
	@within Transport
	@function peek
	@return Driver?
	@private

	The installed driver, or nil. [Transport.driver] raises when there is none, which is right for
	the send path and wrong for a caller that wants to put back what it found — a test that installs
	a fake has to leave the real one where it was, or everything after it sends into a hole.
]=]
function Transport.peek(): Driver?
	return driver
end

--[=[
	@within Transport
	@function uninstall
	@private

	Detaches the transport. Exists so a test can install a fake one and put things back.

	:::caution
	It disconnects nothing. A transport built by [Driver.install] keeps listening on the remotes and
	keeps this side's endpoint, so a second copy of netweave is refused after this as it was before
	([Transport.duplicate]); only what `send`, `publish`, `broadcast` and `invoke` reach is changed.
	:::
]=]
function Transport.uninstall()
	driver = nil
end

return Transport
