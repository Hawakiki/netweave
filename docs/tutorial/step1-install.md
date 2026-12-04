# Step 1 — Install, and turn the solver on

**What you have at the end:** a place where both a server script and a client script can require
netweave, with the type solver that makes its guarantees checkable.

## Put the library where both sides can reach it

netweave is the `src/` directory of this repository. It has no build step: every `require` inside
it is a relative string, and that resolves the same way in Studio and under lune. So installing it
is putting that directory somewhere both peers replicate.

Either of these works:

- Copy `src/` into your project as a folder named `netweave`, under `ReplicatedStorage`. With Rojo,
  that is one line in your project file:

  ```json
  "ReplicatedStorage": {
  	"netweave": { "$path": "path/to/netweave/src" }
  }
  ```

- Or build the package once and insert it: `rojo build default.project.json -o netweave.rbxm` from
  the repository root produces a `Folder` named `netweave`, and dragging it into `ReplicatedStorage`
  is the whole install.

Either way the tree looks like this, and the module you require is the one named `netweave` inside
the folder named `netweave`:

```
ReplicatedStorage
└── netweave            (Folder)
    ├── netweave        (ModuleScript)  ← require this
    ├── api
    ├── codec
    ├── replication
    ├── transport
    └── types
```

There is no `init` module, and there must not be one: for an init file `./` means *sibling of the
directory*, so it could not reach its own children. `CLAUDE.md` §2 has the measurement.

## Turn the new solver on

Half of netweave's guarantees are `type function` errors, and the old Luau solver rejects that
syntax outright. As of the solver's general release, a `--!strict` project stays on the **old**
solver by default. Open **Workspace Properties → Scripting** and enable the new type solver for this
place. ~~Without it, every declaration in this tutorial still runs, but the lines marked "does not
type-check" will type-check.~~ **That sentence was wrong in direction, and it was measured** (luau-lsp
1.69.0, `--flag:LuauSolverV2=false`, the flags `analyze` uses): with the old solver the first thing
you see is netweave's own folder turning red — ~~390~~ more than 600 errors inside `src/`, mostly `This syntax is not
supported` on every `type function` and `read keyword is illegal here` on every read-only field —
plus a handful of knock-on errors in your own declaration file (`Unknown type 't.PayloadOf'`, an
`Expected 'Type<a>', got 'Ranged'`), and not one of the guarantee diagnostics: `tests/api_reject.luau`
produces ~~76 errors under the old solver, none of them the 24 it declares~~ 143 errors under the old
solver, 129 of them inside `src/` and none of them one of the guarantee refusals it declares (re-measured 2026-12-04 with
luau-lsp 1.70.1 after the M6 audit found the first numbers stale; `docs/DESIGN-API.md` §0 has the
breakdown). The library still *runs*,
because the VM does not type-check; the editor does not, and what it says is noise in files you did
not write. So turn the solver on before anything else, and if you see those two messages inside
`ReplicatedStorage.netweave`, that is the setting, not the library.

`docs/DESIGN-API.md` §0 explains why the library requires the solver rather than degrading without
it. The short version: a guarantee that is only sometimes checked is a guarantee nobody can rely on.

## Require it

On the server and on the client, the first lines are the same:

```lua
--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")

local nw = require(ReplicatedStorage.netweave.netweave)
local t = require(ReplicatedStorage.netweave.types)
```

`nw.types` is the same table of constructors, and `local t = nw.types` works for every schema in
this tutorial. The direct require is the one to prefer because it also carries the *type names* —
`t.PayloadOf`, `t.Type` — and a value cannot; Step 2 uses the first of those on its first schema.

Requiring `netweave` in a running game — Play, Run or a live server — installs the transport. It
creates a folder named `NETWEAVE` under `ReplicatedStorage` with one `RemoteEvent` and one
`UnreliableRemoteEvent`, connects a flush to `PostSimulation`, and waits. There is nothing to
configure: a game that declares its channels has already said everything the transport needs, and the
rate, the audience and the batching are not decisions to be made per game (`docs/DESIGN-API.md` §1).

**One copy per side.** Every script on the server requires the same `ModuleScript`, and every script
on a client does. A second copy of the package on one side — a dependency that carries its own
netweave, or a require from a `Script` under an `Actor`, which gets a copy of every module it
requires — raises when it is required, with `netweave is already running on this server` (or
`client`). It would otherwise be a second endpoint on the same two remotes: it would answer each
client's first packet with a protocol that has none of your channels in it, and that client would
then refuse everything the real one sends (`PLAN-M6` D-19).

In Studio's Edit mode the same require installs nothing: it creates no folder, connects nothing and
returns at once, because there is no server there to have made the remotes. That is what lets a unit
test runner working in Edit mode require a module that imports netweave. Declaring a namespace,
validating a payload and attaching a handler all work; `send`, `publish`, `broadcast` and `invoke`
raise `... needs a transport, and none is installed`, which is also what they do under lune.

You can check it took:

```lua
print(nw.milestone)  --> "M6"
```

## What you will see when it is wrong

If the solver is off, `nw.command({ data = t.u8, rate = 5 })` — a command with no `authorize` —
analyses clean, and the first time the declaration runs it raises instead:

```
nw.command needs authorize. Build one with nw.policy, or compose several with nw.all. A command
without authorization is the shape of every Roblox exploit writeup; if this channel genuinely
carries no authority, declare it a signal.
```

With the solver on, the same declaration is refused at that line in the editor, before anything
runs. Every message in the library is written to name the fix rather than the rule, and
`tools/messages.luau` checks that they do. Step 2 declares a channel that earns a clean line.

**Next:** [Step 2 — Declare a namespace](step2-declare.md)
