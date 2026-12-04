--!strict
--!optimize 2

--[=[
	@class Blame
	@private

	Where a declaration error points: at the game's line, wherever netweave's own frames sit between.

	```lua
	error(`nw.{class} needs a positive finite rate ...`, Blame.level(3))
	```
]=]

--[[
	A fixed `error` level counts frames, and netweave cannot know how many of its own stand between
	the check and the game (M6 audit DOC-6, M6-54). Measured under lune, at `88e0252` and again on
	`develop`: `nw.namespace` and `nw.configure` errors named a line in `src/netweave.luau`, because
	their wrappers are a frame the inner level did not count; and five of `Channel`'s helpers named no
	position at a module's top level and the *caller's* line inside a function — one frame too far,
	which fits `--!optimize 2` inlining a small local helper into its constructor, so the frame the
	level counted no longer exists. The level is therefore found, not counted: the first frame whose
	source is not under this package.

	The package is read off this module's own source: `…/src/api/Blame` under lune, a full name such
	as `ReplicatedStorage.Packages.netweave.api.Blame` on Roblox. Separators are folded to dots,
	because lune spells one path with both. A source this cannot read falls back to the fixed level
	the caller passed, which is what it did before.
]]

local Blame = {}

--[[
	Does: returns `source` with every `/` and `\` turned into `.`, so one prefix compares across
	      lune's mixed separators and Roblox's dotted full names.
	Effects: none; allocates the new string.
	On error: none.
	Requires: none.
]]
local function fold(source: string): string
	return (string.gsub(source, "[/\\]", "."))
end

--[[ Everything up to and including the folder `api` sits in: `…src.` under lune, `…netweave.` on
     Roblox. Nil when this module's source has some other shape, and then `level` falls back. ]]
local PACKAGE: string? = string.match(fold(debug.info(1, "s") or ""), "^(.+%.)api%.Blame$")

--[=[
	@within Blame
	@function level
	@param fallback number -- the level the caller would have passed to `error` itself
	@return number -- the level to pass to `error`, counted from the caller

	The `error` level that names the first frame outside netweave: the game's line.

	:::caution
	Only for errors about the game's own source — a declaration, a configuration — never for wire
	data, which never reaches `error` at all (G4). It walks the stack with `debug.info` and builds a
	string per frame, so it belongs on a path that raises, not on one that runs per packet. A frame
	that is not Luau (`pcall`, `require`) counts as outside, so a call made through `pcall` names no
	position, as it did with a fixed level. Off the end of the stack it answers 0: no position.
	:::
]=]
function Blame.level(fallback: number): number
	local package = PACKAGE

	if package == nil then
		return fallback
	end

	--[[ Frame 1 is this function and frame 2 its caller, the one that calls `error`; the answer is
	     returned relative to that caller, hence the minus one. ]]
	local at = 2

	while true do
		local source = debug.info(at, "s")

		if source == nil then
			return 0
		end

		local folded = fold(source)

		if string.sub(folded, 1, #package) ~= package then
			return at - 1
		end

		at += 1
	end
end

return table.freeze(Blame)
