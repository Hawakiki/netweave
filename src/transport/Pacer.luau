--!strict
--!optimize 2

--[=[
	@class Pacer

	A client's `intent` sends, held to the channel's declared rate.

	An intent is continuous input — aim, movement, a held button — and the class already says stale
	input has no value: the server delivers at most one value per player per tick and coalesces the
	rest. What it could not do was stop the client *sending* the rest. A `send` in every
	`RenderStepped` against `rate = 30` was forty refusals a second at stage `budget`, reported on the
	server, invisible on the client, and every one of them wasted bytes and read as an attack.

	So the client view holds the newest value per intent channel and pushes it at the declared rate,
	through the same token bucket `Budget` runs on the server, keyed by channel rather than by sender.
	A held value is superseded, never dropped and never reported; `nw.diagnostics()` counts what was
	held per channel so a game that over-sends can see it without a refusal (`PLAN-M5` D-6).

	A held value is checked when it is held, by encoding it: one the schema refuses raises at the
	`:send` that supplied it, as a value that goes out at once always did, and what the frame step
	does later cannot raise over it (M6 audit TRANSPORT-12).

	Internal. `Driver` builds one for the client and asks it once a frame, before the flush.
]=]

--[[
	Not for `signal` or `command`, where every packet is a packet and a held one would be a lost
	one. The server's budget stays the enforcement; this is the courtesy that keeps honest traffic
	quiet on it, and a client that bypasses the view still meets the server's.
]]

local Budget = require("./Budget")
local Observer = require("../api/Observer")

local Pacer = {}

--[=[
	@interface Pacer
	@within Pacer
	.send (channel: any, value: any) -> boolean -- pushed now (true), or held for the next tick that has a token (false)
	.tick () -> () -- push every held value whose channel has a token again
	.held (channel: any) -> (any?, boolean) -- what is waiting on a channel and whether anything is, for tests
]=]
export type Pacer = {
	send: (channel: any, value: any) -> boolean,
	tick: () -> (),
	--[[ Two results because the first cannot answer alone: an intent's payload may be optional, and
	     then nil is a value that can be held like any other. ]]
	held: (channel: any) -> (any?, boolean),
}

--[[ `Budget` is keyed by sender, and the client has one peer, so one sentinel is every channel's
     sender here. A table rather than `nil`, because `admit` treats a nil sender as "no budget". ]]
local SELF = table.freeze({})

--[=[
	@within Pacer
	@function new
	@param push (channel: any, value: any) -> () -- what a send that is admitted does
	@param clock (() -> number)? -- injectable for tests; `os.clock` otherwise
	@param keep ((channel: any, value: any) -> ())? -- encodes a value that is about to be held, and raises if the schema refuses it
	@param pushKept ((channel: any) -> ())? -- puts what `keep` last encoded for the channel on the wire; must not raise
	@return Pacer
	@error "(whatever `push` raises)" -- from `send`, at the caller's line, when the value is pushed at once
	@error "(whatever `keep` raises)" -- from `send`, at the caller's line, when the value is over the rate and would have been held. Nothing is held for that send, and a value held before it stays

	:::caution
	`keep` and `pushKept` come as a pair, and `Driver` passes both (`Outbound.hold`,
	`Outbound.pushHeld`). Without them a held value is not checked when it is held: `tick` hands it
	to `push`, and if `push` refuses it the raise comes out of `tick` with the value already taken
	off the waiting list. That is the pacer as it was, kept for a rig that counts pushes and has no
	encoder; it is not a way to run a client.
	:::
]=]
function Pacer.new(
	push: (channel: any, value: any) -> (),
	clock: (() -> number)?,
	keep: ((channel: any, value: any) -> ())?,
	pushKept: ((channel: any) -> ())?
): Pacer
	local budget = Budget.new(clock)

	--[[ The newest value per channel that is waiting for a token, and the channels waiting, as an
	     array so a tick walks only those and a channel that never over-sends costs nothing here. ]]
	local held: { [any]: any } = {}
	local waiting: { any } = {}

	--[[
		Where each waiting channel sits in `waiting` — and **being in this table is what "a value is
		held" means**, not `held[channel]` being something.

		It was the value. `nw.intent({ data = t.optional(...) })` is a legal declaration and a
		released input is a natural nil, so a held nil read as "nothing held": every such send put
		the channel on `waiting` again, and the ticks that followed pushed the newest value first
		and a stale nil for each duplicate behind it. Measured: five held sends of nil and then one
		of 8 went out as `8, nil, nil, nil, nil, nil`, so the last thing the server was told was
		not the last thing the game sent (M6 audit TRANSPORT-6).

		The index rather than `true`, because it is there to be used: `release` no longer searches
		the array. Three tables refilled in place, so holding still allocates nothing once a
		channel has waited once.
	]]
	local slots: { [any]: number } = {}

	--[[
		Does: stops holding a value for `channel`. A channel that is not waiting is left alone.
		Effects: clears `held[channel]` and `slots[channel]`, and removes the channel from the
		         `waiting` array by moving the last entry into its place and giving that entry its
		         new index in `slots`, so the order of `waiting` changes.
		On error: none
		Requires: none. A caller walking `waiting` has to walk it backwards, as `tick` does.
	]]
	local function release(channel: any)
		local slot = slots[channel]

		if slot == nil then
			return
		end

		held[channel] = nil
		slots[channel] = nil

		local count = #waiting
		local last = waiting[count]

		waiting[count] = nil

		if slot ~= count then
			waiting[slot] = last
			slots[last] = slot
		end
	end

	return {
		--[[
			Does: sends `value` on an intent channel at no more than its declared rate. With a token
			      in the channel's bucket it is pushed now and true is returned; without one it
			      becomes the channel's held value, replacing any held before, and false is
			      returned.
			Effects: takes a token from this pacer's own `Budget`, keyed by channel. Pushing drops
			         whatever was held for the channel, as older. Holding calls `keep`, which
			         encodes the value; then writes `held[channel]`, adds the channel to `waiting`
			         and `slots` if it was not there, and counts one in `Observer.pace` under the
			         channel's name. A replaced value is not reported.
			On error: raises whatever `push` raises when the value is pushed now, and whatever
			          `keep` raises when it would have been held — the encoder's error, for a value
			          the schema forbids, either way at this call. A `keep` that raises leaves the
			          pacer as it was: what was held before is still held, and nothing is counted.
			Requires: `channel` declares a `rate`; without one every send is pushed at once. `value`
			          may be nil, where the channel's payload is optional: it is held like any other.
		]]
		send = function(channel: any, value: any): boolean
			if budget.admit(channel, SELF, 0) == nil then
				--[[ Admitted, so this is the newest and anything held is older than it. ]]
				release(channel)

				push(channel, value)
				return true
			end

			--[[ First, and before anything here changes: this is where a value the schema refuses
			     raises, and the game's `:send` is the frame it should raise in. ]]
			if keep then
				keep(channel, value)
			end

			if slots[channel] == nil then
				table.insert(waiting, channel)
				slots[channel] = #waiting
			end

			held[channel] = value
			Observer.pace(channel.qualified)
			return false
		end,

		--[[
			Does: pushes the held value of every waiting channel whose bucket has a token again, and
			      stops holding it. Channels still without a token keep waiting.
			Effects: for each channel that goes out: a token is taken, `held`, `waiting` and `slots`
			         lose the channel, and `pushKept(channel)` is called — under `Driver`, the
			         bytes `keep` encoded at the send, appended to the batch for the server. Without
			         a `pushKept`, `push` is called with the held value, nil included.
			On error: none with `keep` and `pushKept`, which is how `Driver` builds it: the value
			          was encoded when it was held. Without them it raises whatever `push` raises
			          for a held value the schema forbids; the value has been released by then and
			          is not retried, and the channels not yet walked wait for the next tick.
			Requires: called once a frame, before the flush that should carry these packets.
		]]
		tick = function()
			--[[ Backwards, because a channel that goes out is swap-removed from the end. ]]
			for index = #waiting, 1, -1 do
				local channel = waiting[index]

				if budget.admit(channel, SELF, 0) == nil then
					local value = held[channel]
					release(channel)

					--[[ A local, because neither solver narrows a captured parameter. ]]
					local sendKept = pushKept

					if sendKept then
						sendKept(channel)
					else
						push(channel, value)
					end
				end
			end
		end,

		--[[ The value as the game handed it over, kept for this and for a pacer built without
		     `keep`. With one, what goes out is what `keep` encoded at the send. ]]
		held = function(channel: any): (any?, boolean)
			return held[channel], slots[channel] ~= nil
		end,
	}
end

return Pacer
