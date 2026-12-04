--!strict

--[[
	The declaration for the live probe, required by both sides.

		rojo build live.project.json -o netweave-live.rbxl

	Then, in Studio: Test → Clients and Servers → 2 (or more) players → Start. Nothing in the suite or
	the benchmark has ever run with two real clients on real remotes; this place is where that happens.
	The server script prints a line every five seconds and the clients print theirs, and the console
	of each is the measurement.

	First run, 2026-09-19, two players, Studio uncapped at ~230 server frames a second: whisper 5/5
	mine and 0 not mine on both clients; scores 50 subjects and ~11,000 changes per five seconds on
	both; hover 300 per five seconds on the wire per client with the rest paced and nothing refused;
	markers 23,000 a second per client on the unreliable path and the same on the reliable one, no
	second missed; the stage ran once; two leaves with no error line. Two probe bugs on the way, both
	caught by the library's own reports: `t.u53` for a UserId that is negative in a local test, and a
	place with no floor, so the characters fell and respawned and `nearby` honestly found nobody.

	Every class the transport treats differently is here once, so a real multi-client session
	exercises all of them: an intent sent every frame (the client pacer), a command with a policy (the
	server stage), an owner event (per-recipient buffers), a replicated table (baselines per client,
	forgotten on leave), and a state channel with a `nearby` audience published for many subjects a
	frame (the recipient walk that has never been measured with more than one player).
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local nw = require(ReplicatedStorage.netweave.src.netweave)
local t = require(ReplicatedStorage.netweave.src.types)

type Score = { kills: number, deaths: number, streak: number }

local scores: { [number]: Score } = {}

--[[ A policy with a server stage, so a live session shows the stage running once on the server
     and never on a client: the client console would raise at load if it ran there. ]]
local greeted = nw.policy(function()
	local banner: string? = nil

	return function(_ctx: nw.Ctx, _request: { seq: number })
		return if banner then nw.allow() else nw.deny("the stage did not run")
	end, function()
		banner = "the stage ran on the server"
		print(`[live] {banner}`)
	end
end)

local live = nw.namespace("live", {
	--[[ Sent every RenderStepped by the client, against a rate of 30: the pacer's live test. ]]
	hover = nw.intent({
		data = t.struct({ slot = t.u8(0, 7), x = t.f32(-512, 512), z = t.f32(-512, 512) }),
		rate = 30,
		unreliable = true,
	}),

	ping = nw.command({
		data = t.struct({ seq = t.u16 }),
		rate = 5,
		authorize = greeted,
	}),

	--[[ `i53`, not `u53`: the players a local server test creates have UserIds -1 and -2, and the first
	     two-player run refused every whisper inside the handler for exactly that — reported at
	     `handler`, as G4 says, and a probe bug rather than a library one. ]]
	whisper = nw.event({
		data = t.struct({ seq = t.u16, to = t.i53 }),
		audience = nw.audience.owner,
	}),

	scores = nw.replicate({
		subject = t.u16,
		data = t.struct({ kills = t.u16, deaths = t.u16, streak = t.u8 }),
		audience = nw.audience.everyone,
		store = nw.store.of(scores),
	}),

	--[[ Published for every marker part in the workspace, every frame, to players within fifty studs
	     of it. The server prints what that loop costs per frame; it is the number nobody has. ]]
	marker = nw.state({
		data = t.struct({ id = t.u16, heat = t.u8 }),
		audience = nw.audience.nearby(50),
		unreliable = true,
	}),

	--[[ The same publish on the reliable path, which is batched into one remote call per client per
	     frame where the unreliable one is a call per subject. The first two-player run saw the
	     unreliable markers arrive in bursts with whole five-second windows of nothing; this is the
	     control that says whether that is the unreliable path or the probe. ]]
	markerReliable = nw.state({
		data = t.struct({ id = t.u16, heat = t.u8 }),
		audience = nw.audience.nearby(50),
	}),

	--[[
		GitHub #5, on real remotes. Once a second the server publishes `beside`, then `carried`, then
		`beside` again, in one frame and so in one batch — and every other second the Part `carried`
		names is in `ServerStorage`, where no client can see it. That one `carried` is refused at
		`parse` on each client as a missing instance; both `beside` either side of it have to arrive,
		every second, and the next `carried` with them. Before the fix the hidden Part took the
		second `beside` and everything else behind it in the batch.
	]]
	carried = nw.event({
		data = t.struct({ seq = t.u16, part = t.instance("BasePart") }),
		audience = nw.audience.everyone,
	}),

	beside = nw.event({
		data = t.struct({ seq = t.u16 }),
		audience = nw.audience.everyone,
	}),
})

--[[
	The skew probe: one client on another build, to measure the two windows the hello leaves open
	(`docs/WIRE-FORMAT.md` §4, "When the hello travels"; M6 audit TRANSPORT-4 and API-6).

	**Written 2026-12-04 and not yet run.** Nothing below has been in Studio; the first run is the
	check of the probe as much as of the library, as the first run of this place was.

	Start with **three** players. The third (`UserId` -3 in a local test) declares the one field
	below as `t.i8` where everyone else, the server included, declares `t.u8` — so its protocol hash
	differs, the server refuses it at `protocol` from its hello on, and its console fills with
	refusals of everything the server sends once the server's answer has arrived. That is the probe
	working. A two-player run is not changed by any of this.

	What is being measured is what gets through *before* each side knows:

	- `early` — the first thing every client does is send thirty-two of these, unreliable, in the
	  frame its hello is fired in. The hello is fired first and travels on the reliable remote; these
	  travel on the other one. The server prints how many reached its handler from each player. From
	  the stale client the right number is **0**; anything else is an `UnreliableRemoteEvent`
	  overtaking a `RemoteEvent` fired before it, read under the server's schema, and is the residual
	  `WIRE-FORMAT` §4 says has not been measured. An honest client's count is the control: near
	  thirty-two, less whatever the unreliable path lost.
	- `tell` — the server publishes one to each player every frame for their first three seconds,
	  always `n = 200`. A client prints how many its listener was handed and how many of those were
	  not 200. On the stale client every one handed over is a server packet decoded under the wrong
	  schema before the server's answer landed (200 read as an `i8` is -56), and the count is how
	  wide that window is in packets.

	Through `any`, because one field's type is chosen at run time and the type functions refuse a
	schema they cannot read. What is under test is the bytes.
]]
local stale = RunService:IsClient() and Players.LocalPlayer.UserId <= -3
local field: any = if stale then t.i8 else t.u8

local skew = (nw.namespace :: any)("skew", {
	early = (nw.signal :: any)({
		data = (t.struct :: any)({ n = field }),
		rate = 60,
		burst = 64,
		unreliable = true,
	}),

	tell = (nw.event :: any)({
		data = (t.struct :: any)({ n = field }),
		audience = nw.audience.owner,
	}),
})

return {
	ns = live,
	scores = scores,
	skew = skew,
	stale = stale,
}
