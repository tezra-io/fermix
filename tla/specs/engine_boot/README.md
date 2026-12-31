# engine_boot: one engine per home

Models what happens when more than one process boots a supervision tree on
one home. Every rail of the engine settles, as it starts, the rows no worker
of its own VM holds: `Jobs.Scheduler` fails a job run left running,
`Temporal.Scheduler` resets a reminder left delivering, `Harness.Manager`
ends a coding run interrupted, `Meetings.Sweep` fails a meeting,
`PhoneCalls.Manager` settles a call and asks the provider to hang it up.
Each of those is right only when the worker really is gone, and a boot can
tell that only while no other engine serves the home. The daemon lock
(`Fermix.CLI.Daemon.Lock`) is that proof.

What it is about: the lock is taken before anything it protects. A daemon
boot takes it first, before it reads or writes the home and before any child
starts; a boot that finds it held starts nothing and leaves the home as it
found it. A command that boots the tree in a process of its own beside the
daemon takes no lock, since it is not the home's engine, and starts no rail:
its tree ends before the first one, and no other child of it settles what
an ended engine left, neither one before that end nor, in a source run, the
channels application's.

The other specs that model a boot sweep (`job_runs`, `reminder_delivery`,
`harness_delivery`, `open_loop_lifecycle`, `cue_inbox`) each assume one
engine and model the sweep of a row whose worker is gone. This spec is where
that assumption is checked.

The modules it describes:
- `FermixCore.Application`: `start_supervision_tree/0`, which for a daemon
  boot takes the lock first (`start_holding_home_lock/3`) and only then remembers
  the role, prepares the home (`prepare_home/2`), writes the ownership marker
  (`maybe_daemon_socket/0`, `EngineOwner.record/0`) and starts the children
  (`supervision_children/3`: a daemon boot's every child, any other boot's
  only those through `MainAgent`, `every_boot_children/3`, and so none of
  the rails in `daemon_children/2`; the list hands `daemon?` to the children
  before `MainAgent` that have work of the engine's own and starts the
  reinstall of a move's plugins in a daemon boot only, `plugin_reinstall/1`);
  `daemon_boot?/1`, the one answer to whether a boot is the daemon's;
  `stop/1`, which lets go of the lock once the tree is down.
- `FermixCore.Plugins.Dist.Installer`: `init/1`, which makes the plugin
  store's directories in every boot and runs its boot sweep, which deletes
  the store's token files, in a daemon boot alone (`boot_sweep/2`).
- `FermixChannels.Application`: `start/2`, which asks `daemon_boot?/1`, and
  `boot_plan/4` (`children/4`), which starts `Voice.CallRowSweep`, the
  application's boot sweep, in a daemon boot alone (`call_row_sweep/1`).
- `Fermix.CLI.Daemon.Lock`: `acquire/2`, a SQLite file beside the control
  socket held in exclusive mode. The operating system lets go of it when its
  process ends, however it ends.
- `Fermix.CLI.Daemon`: `init/1` binds the control socket, the last step of a
  daemon boot. It took the lock itself before this spec's fix.
- The rails' boot reconciliation: `Jobs.Scheduler.init/1`
  (`reconcile_active_runs/1`), `Temporal.Scheduler.init/1` (`boot_sweep/1`),
  `Harness.Manager` and `PhoneCalls.Manager` (`handle_continue(:reconcile)`),
  `Meetings.Sweep`. The spec folds them into one step and keeps one row for
  the phone-call rail and one for the others.

## Pins

The `.tla` header pins these sources by hash, so `make -C tla check` reports
the spec STALE when one of them changes. The comments cite functions by name,
not by line, since the application's pins are by function:

- `apps/fermix_core/lib/fermix_core/application.ex`, by function:
  `start_supervision_tree`, `start_holding_home_lock`, `take_home_lock`,
  `acquire_home_lock`, `start_holding`, `release_home_lock`, `start_tree`,
  `stop`, `supervision_children`, `every_boot_children`, `plugin_reinstall`,
  `daemon_children`, `maybe_daemon_socket`, `daemon_boot?`;
- `apps/fermix_core/lib/fermix_core/plugins/dist/installer.ex`, by function:
  `init`, `boot_sweep`;
- `apps/fermix_channels/lib/fermix_channels/application.ex`, by function:
  `start`, `boot_plan`, `children`, `call_row_sweep`;
- `apps/fermix_core/lib/fermix/cli/daemon/lock.ex`, whole;
- `apps/fermix_core/lib/fermix/cli/daemon.ex`, by function: `init`, `bind`,
  `clear_stale_socket`, `terminate`.

The rails' own sweeps are pinned by the specs that model them.

## Switches

| Switch | Kind | `TRUE` means |
|---|---|---|
| `EnginesCanEnd` | environment | a serving engine dies or is stopped, and its work in flight stays claimed in the database |
| `CommandsCanBoot` | environment | a command boots the tree in its own process beside a daemon (`fermix memory`, a supervised `fermix setup`, or a source run, which goes on to start the channels application) |
| `LockFirst` | mechanism | a daemon boot takes the lock before it reads or writes the home and before any child starts (`start_holding_home_lock/3`); `FALSE` takes it where the control socket binds, after the home was prepared and every rail swept |
| `SweepsAtBoot` | mechanism | each rail settles, as it starts, the rows no worker of its VM holds |
| `SweepNeedsEngine` | mechanism | a command's tree starts no rail: `Application.supervision_children/3` ends a boot that is not a daemon's at `MainAgent`; `FALSE` starts every rail, each reconciling, in any tree boot |
| `EveryChildAsks` | mechanism | no child of a command's tree outside the rails settles what an ended engine left: the list hands the plugin installer `daemon?` (`sweep: daemon?`), and a source run's channels application asks the same question (`Application.daemon_boot?/1`) before it starts `Voice.CallRowSweep` (`boot_plan/4`); `FALSE` runs both sweeps in any tree boot, as before BOOT-2's and BOOT-3's fixes |

The `calls` rail is the phone-call rail; `jobs` stands for the jobs,
reminder, coding-run and meeting rails, and for every other child after
`MainAgent` that settles, ticks or claims (`Application.daemon_children/2`).
A rail's row also stands for the work in flight a child outside the rails
settles at its start: a signed-in plugin's token file, which the daemon's
token manager writes and its plugin's helper reads, and the chat row a
closed call's task is about to write. The model folds the tree's start into
one step (`StartRails`), so such a child's sweep is that step's sweep, and
`EveryChildAsks` is the one switch it takes. It stands beside
`SweepNeedsEngine` in the one place either is read (`Sweeps`): with either
off, a command's tree settles every row. So `10_needs_every_child_asks`
explores the states `08_needs_sweep_needs_engine` does, and the model tells
neither BOOT-2 from BOOT-3 nor either of them from BOOT-1. It records that
the rule now rests on these children too; what holds each of them to it, one
by one, is ExUnit (`application_command_tree_test.exs`,
`application_daemon_boot_test.exs`).

## What holds

Two `holds` checks. `01_one_engine_sweeps` is two daemons on one home, with
engines that end with work in flight. `07_command_spares_engine_work` adds a
command's tree beside the daemon.

| Rule | Claim it checks | Needs |
|---|---|---|
| `OnlyGoneWorkIsSwept` | no boot settles a row a running engine's worker holds, a command's tree beside the daemon included, whichever of its children would sweep: the claim every rail's reconciliation rests on | `LockFirst` (01), `SweepNeedsEngine` and `EveryChildAsks` (07) |
| `RefusedBootWritesNothing` | "a second daemon that finds it held does not start" (`Fermix.CLI.Daemon`): a refused boot leaves the home unwritten, its ownership marker included | `LockFirst` |
| `ServingEngineOwnsClaims` | once an engine serves, every claim in the database is one of its own workers', so what an ended engine left never stands in the way | `SweepsAtBoot` |

Witnesses: `Witness_RefusedBesideWork` (a second daemon is refused while the
first engine's work is in flight), `Witness_GoneWorkSwept` (an engine ends
with a row claimed and the next engine's rails settle it) and
`Witness_CommandBesideWork` (a command's tree is up beside an engine whose
work is in flight).

## Finding, fixed: a second daemon swept the running engine's work before it was refused

The lock was taken by the control socket's process, one of the last children
of the tree, so everything before it ran in a boot that was about to be
refused. `02_needs_lock_first_sweep` is that boot, in nine states: the first
engine serves and holds a row; the second daemon starts, prepares the home,
and its rails settle the first engine's row; only then does its socket find
the lock held. In the code that meant, for a second `fermix run` on a
running home: the running engine's job runs marked failed
(`reconcile_active_runs/1` is synchronous in `init/1`), its reminders reset
for a second send, its coding runs ended `interrupted`, its meetings failed,
its phone call settled `closure_unconfirmed` and hung up, the home's
ownership marker rewritten (`EngineOwner.record/0` ran while the child list
was built) and `prepare_home/2`'s writes made. It was not a narrow race:
`Lock.acquire/2` waits out a reader for up to two seconds before it answers
that the lock is held. A service manager that restarts a refused daemon
repeated all of it at every attempt.

Fixed in 0705a4fc0: a daemon boot takes the lock first
(`Application.start_holding_home_lock/3`), keeps it in the application's state and
lets go of it in `stop/1`. `Fermix.CLI.Daemon` no longer takes or releases
it.

## Findings

### BOOT-1: a command that boots the tree sweeps the running engine's work (fixed)

Found by `10_command_sweeps_engine_work` (ten states), in v0.20.0 and wider in
0.21. `fermix memory` and a supervised `fermix setup` start the core tree in
a process of their own (`Application.cli_dispatch/2`) and take no lock, which
is right since they are not the home's engine, and then ran the rails' boot
reconciliation anyway: the daemon serves and holds a job's row, the command's
tree starts, and its rails settle that row. In the code, with a daemon
running and the command run beside it, `Jobs.Scheduler.init/1` failed every
unsettled run whose runner was not in its own VM (`reap_orphaned_run/2`) and
armed timers that claim due jobs, retries and heal runs;
`Temporal.Scheduler.init/1` returned every `delivering` reminder to
`pending`; `Harness.Manager` ended every active local coding run
`interrupted`; `Meetings.Sweep` failed every live meeting; and the open-loop,
cue, skill-curation, snapshot, trip and release-table timers ran beside the
daemon's. Each was gated on the build and not on the boot being the home's
engine; only the phone-call rail asked (`phone_calls_opts/2`,
`reconcile: daemon?`).

Fixed for 0.21.0 by stopping a command's tree before the first rail, the
owner's choice over handing every rail the phone-call rail's option.
`Application.supervision_children/3`
starts the children after `MainAgent` (`daemon_children/2`) only in a daemon
boot (`daemon_boot?/0`, the boot that holds the home's lock), and every other
boot (`fermix memory`, a supervised `fermix setup`, `iex -S mix`, `mix run`,
`mix test`) ends at `MainAgent`, which a memory review tells that the runtime
context changed. The phone-call rail's own option went with it. The spec lost
`EngineOnly`, the rails that asked for the daemon, since every rail now does:
`07_command_spares_engine_work` holds `OnlyGoneWorkIsSwept` with a command
beside the daemon, and `08_needs_sweep_needs_engine`, with the rails in every
tree again, is the old counterexample, in the same ten states.

### BOOT-2: a command's tree swept the plugin store's token files and started every MCP server again (fixed)

BOOT-1's cut left every child before `MainAgent` in every tree
(`every_boot_children/2`), and two of them still did the engine's own work
in `fermix memory`, a supervised `fermix setup`, a source run and
`mix test`. `Plugins.Dist.Installer.init/1` ran the plugin store's boot
sweep (`Store.sweep_transient!/1`), which deletes every `plugins/run/*.token`:
the access token a signed-in plugin's helper reads
(`FERMIX_PLUGIN_TOKEN_FILE`), which the daemon's token manager writes when
the helper starts and again at each refresh. The store lock the sweep takes
keeps it off an install in flight, not off these files, which are not
written under it. So with the daemon serving a signed-in plugin, the
command's tree started and deleted the file, and the plugin's calls until the
daemon's next refresh found no token. The task after the installer,
`Plugins.Dist.Reinstall`, took the record of the plugins a move brought,
downloaded them and wrote the record back, with tries ten seconds apart, in a
process that halts when its command ends. And `MCP.Supervisor.init/1` read
the configured list (`default_servers!/0`, through `McpSource.server_specs/0`,
which also has a token manager of the command's own write a signed-in
plugin's token file and deletes the others) and started every configured MCP
server a second time beside the daemon's; a reload or a sign-in in that tree
(a source run's setup page) started more.

In the model the token file is the daemon's row and the installer's sweep
the command's tree settling it. `10_needs_every_child_asks`, with
`EveryChildAsks = FALSE`, breaks `OnlyGoneWorkIsSwept` in ten states: the
daemon starts, takes the lock, serves and holds a row; the command starts,
prepares the home, and its tree's start settles that row. The second MCP
servers settle nothing and are not modelled (below).

Fixed in 8ba73ffbd. The list hands `daemon?` to the installer
(`sweep: daemon?`) and to the MCP supervisor (`serve?: daemon?`), as it
already did to the browser supervisor (`bridge: daemon?`), and starts
`Reinstall` in a daemon boot only (`plugin_reinstall/1`); no child decides
from the environment, and each does that work only when its start says so:
one started without the option sweeps nothing and serves nothing. The
installer makes the store's directories in every boot and sweeps in the
daemon's alone (`boot_sweep/2`). The MCP supervisor of any other boot starts
no server, at its start, on a `reload/2` (whose desired list is then empty
and never read from the configuration) or on a `restart_server/4`
(`{:error, :not_serving}`), each asking the tree it is given whether it
serves, and its registry and budget still answer a lookup, a stop and a tool
list. `07_command_spares_engine_work`
holds the rule with `EveryChildAsks`, and `application_command_tree_test.exs`
starts the list's own entries for each kind of boot.

### BOOT-3: a source run started the channels application's transports and its boot sweep beside the daemon (fixed)

The channels application starts after the core tree. A packaged command
never reaches it, since it halts inside the core's start, but a source run
(`iex -S mix`, `mix run`, `mix phx.server`) whose `FERMIX_HOME` names a home
does, whether or not that home's daemon runs. Its plan (`boot_plan/3`) asked
a private copy of `daemon_boot?` only for the companion and browser-host
sockets and started the rest: every enabled transport a second time beside
the daemon's (Telegram's poller, Discord's gateway, Slack's Socket Mode,
Signal, iMessage, ACP's socket, the phone's subtree); a device's link to its
primary and the Messages it carries; a candidate's enrollment and move; the
primary's enrollment window, which at its start drops an expired window's
secret from `mobile/enrollment.json` and arms the expiry; the accessories
port watcher; and `Voice.CallRowSweep`, admitted in every build but a test's
(`settles?/0`). That sweep fails, at its start, every gist a closed call's
record still owes and writes the call's chat row from the record, taking the
task that makes them to be gone; beside a running daemon that task is the
daemon's, alive. And the boot held for setup the transports it would never
start, so once setup was finished it asked for a restart that would start
none.

In the model a source run is a command, and the call-row sweep its tree's
settling of the daemon's row: the same ten states of
`10_needs_every_child_asks`. The second transports settle nothing and are not
modelled (below).

Fixed in 8ba73ffbd. The channels application asks core's one question,
`FermixCore.Application.daemon_boot?/1`, public now, and its own copy is
gone. Its plan, `boot_plan/4`, takes the answer: in a daemon boot it starts
the transports, the links, the enrollment window, the accessories watcher and
the call-row sweep and serves both sockets, as before; in any other it starts
the rest, in the same order, and holds nothing for setup.
`07_command_spares_engine_work` holds the rule with `EveryChildAsks`, and
`application_daemon_boot_test.exs` reads the plan for each kind of boot and
the tree the suite's own boot started.

## Done

Every process has made its starts and ended. Where engines never end
(`EnginesCanEnd = FALSE`) a serving engine with nothing left to take is also
an end.

## Bounds

Two processes, three starts each, two rails, two claims in all. With three
processes, four starts and three claims, `01_one_engine_sweeps` holds over
59,100 distinct states and `07_command_spares_engine_work` over
365,778, the same with `EveryChildAsks` as before it.

## Entry points

Every place that does what a step of the model does:

- The boots (`Start`): `FermixCore.Application.start/2`, for the app's
  engine, a packaged daemon (`fermix run`, `service run`), a packaged command
  that boots the tree and halts inside it (`fermix memory`, a supervised
  `fermix setup`, `cli_dispatch/2`) and a source run (`mix fermix.dev`, a
  daemon; `iex -S mix`, `mix run`, `mix phx.server`, `mix test`, commands).
  Which a boot is, `daemon_boot?/1` answers, for both applications.
- The lock (`TakeLockFirst`, `EngineEnds`): `start_holding_home_lock/3`,
  let go of in `stop/1`; before 0705a4fc0, `Fermix.CLI.Daemon.init/1`
  (`BindSocket` with `LockFirst` off).
- The home's writes before the children (`PrepareHome`): `prepare_home/2`,
  and `EngineOwner.record/0` through `maybe_daemon_socket/0`.
- What settles, as a tree starts, the work an ended engine left
  (`StartRails`): the rails' reconciliation, in `daemon_children/2` alone;
  the plugin installer's boot sweep (`Dist.Installer.init/1`,
  `boot_sweep/2`), started in every tree and sweeping in a daemon's alone;
  and `Voice.CallRowSweep`, which the channels application's `boot_plan/4`
  starts in a daemon's boot alone.

Re-read when `every_boot_children/2` became `every_boot_children/3`, taking
the role so that the conversation store child is built for it
(`conversation_store_child/1`: no Repo where the role's tree starts none),
and `supervision_children/3` passed the role on: no child is added, dropped
or moved, and a command's tree still ends at `MainAgent`, so no step this
spec models changed.

Re-read on 2026-12-06 for the vendors' own model lists (`dbf5bc40d`), which
staled the `application.ex` pin: `daemon_children/2` gained
`Providers.ListedModels`, between the snapshot scheduler and the cue tree.
It starts in a daemon's boot alone, as every child after `MainAgent` does,
keeps its lists in memory and writes nothing in the home, so it settles
nothing an ended engine left and holds no rail's row. A command's tree
still ends at `MainAgent`, so no step this spec models changed.

Re-read on 2026-12-29 for an answered approval that keeps its card
(`b4a7f2ae6`), which staled the channels application's pin: `boot_plan/4` ends
with `Companion.ApprovalBackfill` (`approval_backfill/1`), after the call-row
sweep. Like the sweep it starts in a daemon's boot alone, so behind the home's
lock, and a primary's alone. It adds the card an old answer answered to that
answer's row, from a proposal that has already ended, and tells the Macs
connected by then that the row changed: it settles nothing an
ended engine left, claims no row and changes no rail's, and a pass cut short is
finished at a later start. No step this spec models changed.

Re-read on 2026-12-30 for an engine with no home to serve (`2aeaf14ac`), which
staled the channels application's pin: `boot_plan/4` hands the companion
socket's supervisor whose home it serves (`serves/2`), where it handed it a
tunnel or nothing. The supervisor is started at the same place, and serves a
socket in a daemon's boot alone, so behind the home's lock; with no home to
serve it starts no file inbox, and answers each connection and closes it. It
settles nothing an ended engine left and claims no row. No step this spec models
changed.

## Not modelled

- What each rail's sweep writes: the rails' own specs.
- The reader wait in `Lock.acquire/2`: a held lock is refused once it is
  over.
- A lock file that cannot be opened or written: the boot fails with that
  reason at the same step.
- A home's role: every role's daemon takes the same lock at the same step.
- `BootProfile.prepare/2`, which a packaged daemon's boot runs before the
  lock and which makes the web listener's signing key when the home has none.
  A home whose engine runs already has the key, so a refused boot writes
  nothing there either.
- The channels application apart from its boot sweep: a refused core boot
  never reaches it, and neither does a packaged command, which halts inside
  the core's start. A source run (`iex -S mix`, `mix run`, `mix phx.server`)
  does start it, and, not being the daemon's boot, starts none of its
  transports and runs no boot sweep (BOOT-3); the daemon's boot starts both.
- The daemon's other work in a tree, which settles no row an ended engine
  left: a second copy of what it serves (an MCP server, a transport, the
  companion and browser-host sockets, a link to another computer, the
  accessories watcher), the enrollment window and its file, the reinstall of
  a move's plugins, the fetch of a missing screen helper, and the transports
  held for setup. No boot but the
  daemon's does any of it; ExUnit holds that, not this model:
  `application_command_tree_test.exs` (core's tree) and
  `application_daemon_boot_test.exs` (the channels application's plan, and
  `daemon_boot?/1` for a build with the daemon socket on, as `mix fermix.dev`
  turns it on).
