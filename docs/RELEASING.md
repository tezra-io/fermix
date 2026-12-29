# Releasing

The release itself is `.github/workflows/release.yml`, fired by a `v*.*.*` tag; the
per-target smoke gates it runs on every candidate and staged asset live in
`scripts/release/`.

**Who pushes it.** Only the `release-owners` team can create, move or delete a `v*`
tag (a repository ruleset), so the owner pushes the release tag; the automation
account has write access but no bypass.

**What a tag has to name.** `preflight` refuses a tag whose commit is not on `main`
(`scripts/release/refuse_unmerged_tag.sh`), before anything is built: tag the merge
commit of the release pull request, after it merges, and merge a hotfix to `main`
before tagging it. `promote` runs in the `release` environment, so its required
reviewer approves once per release, and that approval publishes the verified draft.
`homebrew` runs only after `promote`, in the `homebrew` environment, which holds
`HOMEBREW_TAP_TOKEN` and is limited to `v*` tags, so the tap moves without a second
approval and the token reaches no other ref.

**The bundled pinned helpers.** Every release tree carries two helpers, each the
build its pin names, with the helper's third-party notices beside it
(`<key>_helper/THIRD-PARTY-NOTICES.txt`, one file for all four targets): the
`fermix-iroh` helper Reach from anywhere runs, pinned by
`apps/fermix_core/priv/iroh_helper/PIN.json`, and the `fermix-sip` phone helper a
Grok phone call runs, pinned by `apps/fermix_core/priv/sip_helper/PIN.json`. One
mechanism places both (`Release.PinnedHelper`, which `Release.IrohHelper` and
`Release.SipHelper` name a helper to; `scripts/release/pinned_helper.py` behind both
pin scripts), and every release verifier holds a tree to both. The Linux packages
also install the notices as `/usr/share/doc/fermix/fermix-iroh-THIRD-PARTY-NOTICES.txt`
and `/usr/share/doc/fermix/fermix-sip-THIRD-PARTY-NOTICES.txt`, which their
copyright file names. `preflight` re-verifies each pin, notices included, against
its GitHub release with cosign (`pin_iroh_helper.py --check`,
`pin_sip_helper.py --check`), so a tag also fails when `github.com/tezra-io/fermix-iroh`
or `github.com/tezra-io/fermix-sip` cannot be reached. Moving either helper to a new
release goes in this order:

1. The helper's release is tagged and published, its bare binaries and its
   `<helper>-THIRD-PARTY-NOTICES.txt` each with a `.sha256`, `.sig` and `.pem`.
2. `uv run scripts/release/pin_iroh_helper.py --tag vX.Y.Z`, or
   `pin_sip_helper.py --tag vX.Y.Z` for the phone helper, rewrites that pin (it needs
   `cosign` on `PATH`, runs this host's build for its `hello` and its `--version`
   line, and refuses a release without the notices); never edit a pin by hand. The
   engine test that holds the pin to the engine then has to pass: for fermix-iroh the
   fermix_channels test that holds its `protocol_version` and `iroh_version` to the
   engine's (`mobile/iroh/helper_pin_test.exs`), for fermix-sip the fermix_core test
   that holds its `protocol_version` to `PhoneLeg.Protocol`'s
   (`phone_calls/phone_leg/helper_pin_test.exs`). A dispatched `linux-packages.yml`
   run then installs and verifies a package carrying the new helper and its notices.
   The pin reaches `main` like any other change.
3. The engine release is tagged.

A source checkout installs this host's pinned helpers with `mix fermix.iroh_helper`
and `mix fermix.sip_helper`. The Mac app picks a helper up at its next engine pin
bump: it signs every Mach-O inside its engine tree by one rule, so a helper the
engine newly carries needs no signing change there.

## Released contracts

An app that has not updated keeps working against every later engine that still
serves it. `test/released_contracts/<tag>/` holds each such release's wire
contracts (the management, Realtime, companion and mobile schemas and golden fixtures, byte for
byte as the tag published them under `apps/fermix_core/priv/`), and
`FermixCore.ReleasedContractsTest` and `FermixChannels.Mobile.ReleasedContractsTest`
hold the engine to them on every run: a released app's version is inside the
engine's window, every method it calls is still served at that version, every frame
it sends still decodes, and every field it reads is still sent, with no type it
never saw: a null its goldens never showed counts as one unless the release's own
schema says that field may be null.

- **After the owner tags a release**, snapshot it on `dev` and commit the new
  directory: `uv run scripts/release/snapshot_released_contracts.py --tag vX.Y.Z`.
  The script reads only the tag, and refuses a snapshot that already exists.
- **A release leaves the set** when the engine stops serving its apps in full: one
  of its protocol versions falls outside the engine's window, or it is more than two
  minor versions behind (the mobile protocol's *Where it stands*). Delete its
  directory in the change that stops serving it, and name the apps that stop
  working in that commit. That is the only way a change that breaks a released app
  ships: otherwise a failing released-contract test is a break to fix, never a
  snapshot to retake.

## Bundled coding worker

Bump `apps/fermix_coding/mix.exs` with the umbrella and the other engine
applications. Each distribution includes the same runtime and an independent
`coding.boot` entry. The app archive, standalone extraction and both installed
Linux packages run `scripts/release/verify_coding_worker.sh` against their own
payload. It exercises the production engine launcher, build identity and
process cleanup with a local echo. On Linux it starts the packaged
`fermix_watch` on a release directory and checks the startup receipt.
It needs no vendor installation or login.
A failed probe blocks publication. Never substitute a different worker.

### Rollback

**The rule.** A home can go back to the oldest release whose settings
generation and store floors its data satisfy, and to no older one.

- **Settings.** Every save stamps `config.toml` and `machine.toml` with the
  writer's settings generation (`generation` in `[fermix_core.settings]`,
  `Setup.SettingsGeneration`), and so does each writer that changes a line in
  place (the engine role, a machine table, a moved home's settings), never
  lowering a stamp it found. An engine that
  reads a file stamped above its own generation runs without every key and table
  it does not know, and every value its boot guards refuse, names them once at
  warning, and writes them back unchanged when it saves; a file at or below its
  generation is its own, and an unknown key or refused value there is still
  refused as a typo. A withheld value counts as never chosen, so nothing runs
  on a default it was not written for: one that other keys are checked against
  withholds them all, one a cue source cannot run without withholds that
  source, one whose default would widen what is shared or where data goes runs
  its section with its own switch off, and one with neither a switch nor a
  state where nothing is chosen still stops the boot (below). The boot's
  move of keys between the two files changes nothing while either is stamped
  above the engine's generation. The registry is kept per file, with the values
  each guard accepts, so a change that adds or removes a settings key, moves one
  between `config.toml` and `machine.toml`, or adds a value a boot guard accepts
  (a provider, backend, mode, effort or streaming kind), a key it withholds, or
  a key's declared requirement (below) raises `@generation` by one
  (`settings_generation_test.exs` fails until it does, and prints the registry
  copy to check in). A removed key stays readable as
  retired (accepted, dropped and named once at warning, as `sites` is in
  `ComputerHistory.Config`'s `@retired`) for as long as the rollback target can
  still write it: the target knows the key and writes it on every save, and a
  file it saved carries a stamp at or below the newer engine's generation, where
  an unknown key is refused as a typo.
- **What still stops the boot.** A newer value of these keys stops an older
  engine's boot by name, because running without it is worse than stopping
  (`ConfigStore.settings_guards/0` gives each reason): `[fermix_core]
  secret_store`; `[sandbox] mode`; an env source's `source` under `[sandbox.env]`;
  `[fermix_core.engine] role`; `[fermix_core.computer_history] summarizer`, in
  either file; `[fermix_core.agent] provider`; `[fermix_core.transcription]
  backend` and `dictation_backend`; `[fermix_core.tools.place_search] backend`;
  and a provider's `primary` and `auth_mode`. Every form and range check stops it too, in a newer
  file as in any other (a fraction where a whole number was, a limit past the
  old range, a list where a string was), so a key never changes its form or
  widens its range: a later release that needs another adds a key.
- **What a newer key requires.** A key an older engine must not simply run
  without declares what that engine must do instead
  (`ConfigStore.settings_requires/0`): turn its section's switch off, or refuse
  the file naming the key; a key that declares nothing is run without. Every
  write records each declared key the file holds beside the stamp, as
  `requires` in `[fermix_core.settings]`: an array of inline tables, each naming
  its table by path, a string a segment, so a name holding a dot or a space is
  read one way (`{path = ["fermix_core", "providers", "anthropic"], key =
  "primary", action = "refuse"}`, or `action = "off"` with `switch` beside it).
  An engine that reads a file stamped above its generation applies each entry
  for a key it does not know, names it once and writes the entry, as it was
  written, and the key back when it saves; a refusal recorded for a key it
  cannot find in the file (its decoder splits a table header on every dot,
  quoted or not) stops the boot too. An action word it does not know reads
  as refuse and a field it does not know is ignored, so a later generation
  can add either; an entry missing its `path`, `key` or `action`, or
  holding one of the wrong type, stops the boot naming the record. This form
  is frozen with generation 2, as every reader of it is. A provider table
  marked `primary = true` is one such entry. The registry copy carries every
  declaration.
- **Stores.** `memory.db`, `device/coding.db` and `device/history.db` each hold
  a set of floors (the `store_floor` table, one row per floor, `StoreFloor`):
  each floor is a migration a reader must know to read the file safely. Each
  migration declares its floor (`Memory.Repo` `@migration_floors`,
  `Harness.MachineStore.Sql` `@migrations`, `ComputerHistory.Spool`
  `@migration_floors`): 0 for an additive change an older engine can read past,
  its own version when it changes what existing rows mean, and the store adds
  that version to its floors once the migration has run. Floors are only added,
  never removed. An engine opens a store only when it knows every floor the store
  holds; otherwise it refuses the store by name, changes nothing in it, and runs
  without it (`memory.db` stops that engine's start, `coding.db` makes Code
  unavailable, `history.db` records nothing). A declared floor of 0 is checked
  against the schema the store was released with (`store_schema_test.exs`). A
  migration that raises a `memory.db` floor also raises `Home.Readable`'s
  `@home_format` (`readable_test.exs` holds the two together), so an older engine
  refuses an archive or a move of that home too. For `coding.db` and `history.db`
  the copy also holds each table's `CREATE TABLE`, indexes and triggers, so a
  narrower constraint, a new unique index or trigger, or a changed index or
  trigger on an existing table asks for a floor; only a floor the same change
  raises excuses it, and a floor no longer declared fails.
- **The release notes.** A release that raises a floor or the settings
  generation says so in its `CHANGELOG.md` entry: the store or the settings, the
  new floor or generation, and the oldest release that still reads them. That
  release is the new rollback target. A release that raises a `memory.db` floor
  names no older release: it is its own rollback floor.
- **A released generation is frozen.** The release pull request records the
  tree's settings generation as released, once, with
  `uv run scripts/release/settings_released.py --record`: it adds the registry
  copy under its number to `released.json` beside it, and changes nothing when
  that number is already there. `preflight` refuses a tag whose generation is
  not recorded (`--check`), and `settings_generation_test.exs` fails a tree whose
  copy differs from the one released under its number, or sits below a released
  number. A change after a release therefore takes the next number, and two lines
  that used one number fail that test when they meet, never in a home.
- **The target and its rehearsal.** `scripts/release/rollback_target.json` names
  the rollback target. `release.yml` runs `scripts/release/verify_coding_rollback.py`
  in its own `rollback-rehearsal` job, which `stage-release` waits on: it seeds a
  home with the target's published app engine (its checksum and signature checked
  against the target's tag), starts the candidate on it, rolls back to the
  target, and starts the candidate twice more. The target's step
  (`fixtures/coding_target.exs`) reads `coding.db`'s and `history.db`'s floors
  with plain SQL, never through the target's own store code, and requires the
  target to open each store exactly when it knows every floor in it and to refuse
  it by the lowest floor it does not know otherwise. While it refuses `coding.db`
  it must refuse a one-shot run with that store's refusal; a target from before
  Code's ledger move must also refuse one on a computer whose `coding.db` it can
  open, because `memory.db` holds Code's ledger fence. The target's step reads
  `memory.db`'s floors first; a target that refuses it starts nothing, writes
  nothing and saves nothing, which in the release job stops the rehearsal with
  the answer that the candidate is its own rollback floor. Otherwise it writes a
  message, which the candidate must read back, and saves the settings, into
  which the candidate's step wrote a key and a guarded value the target's
  registry lacks, taken from the difference between the two registries (the
  baseline's step dumps the target's), beside a recorded `requires` entry. The
  rehearsal refuses a stamp that went down, a floor a store lost, any of those
  three the target did not write back, and any change to the coding records. A
  target file that names no release fails the run, unless it says the candidate
  is the first floor-aware release or that it raises a `memory.db` floor
  (`raises_memory_floor`: the candidate's own version and that floor), since an
  older engine cannot start on that home and the release is its own rollback
  floor. The job checks either claim against the code instead of rehearsing
  (`rollback_target_test.exs`): the first, settings generation 1 and no floor in
  any store the code declares (`FermixTestSupport.DeclaredStores`); the second,
  the build's own version and a declared `memory.db` floor, so a later release
  that raises nothing fails until it names its target. The same test runs in
  every CI suite, so a merge that keeps a claim on a tree it no longer holds for
  fails before any tag.
- **The rehearsal before a tag.** The driver and its three fixtures also run in
  every CI suite against the tree's own test build
  (`verify_coding_rollback.py --source`, `rollback_rehearsal_test.exs`): every
  stage on that one build, then the target's step again for each store in turn
  (`coding.db`, `history.db`, `memory.db`), each on its own copy of the upgraded
  home holding a floor no engine knows there, which the target must refuse by
  that floor, leaving that store (for `memory.db`, the whole home) unchanged. A fixture
  that names a module, a function or a shape the tree no longer has fails there,
  not in the release job after a tag. That run proves the fixtures run; only the
  release job, with the target's published engine, proves two releases can trade
  a home.

Run the rehearsal by hand against extracted app engines (each must support the
release `eval` command and carry its source commit), after
`MIX_ENV=test mix compile --warnings-as-errors` has built the isolated secret
writer the fixtures use, or against the checkout's test build alone with
`--source` in place of the three engines:

```sh
uv run scripts/release/verify_coding_rollback.py \
  "$target/bin/fermix_app_engine" \
  "$target/bin/fermix_app_engine" \
  "$candidate/bin/fermix_app_engine"
```

**Before a planned rollback**, stop admissions and drain active work while owners
can still answer or stop it, and set `enabled = false` under
`[fermix_core.harness]` in `config.toml` before starting the older release, so
neither coding path starts while the two releases change places. Keep the
machine's own consent and grants intact, and restore the setting once the older
release has started cleanly. Never discard a database or resend a turn to make a
downgrade pass; with no release the data satisfies, keep new launches paused and
repair forward.

### First floor-aware release

The mechanism ships in a release of its own, cut from `dev`, before any release
that raises a floor or adds a settings key. Code (M61) does both: it adds
`coding`, and `code_briefs`, which it has retired since (settings generation 2),
and moves the one-shot runs
into the machine ledger (`coding.db` floor 2). Rolling back below the first
floor-aware release is not supported.

**Code is on `dev` since `5b1b632e9`.** This release is therefore cut from a
branch at `6d261782b`, the last commit of `dev` before Code, and takes what it
needs from `dev`'s history, which holds every commit named below. In this section
`dev` means `dev` at `6d261782b`, and Code's line, or this branch, means `dev`
since that merge. The release job refuses a release cut from Code's line until
`scripts/release/rollback_target.json` names its rollback target.

**Every install passes through it.** Code's release names the first floor-aware
release as its rollback target, so each way an install moves carries that
release before Code's: the Mac app's pin (`engine/PIN.json` in `fermix-macos`),
the installer's release table (`src/config/engine-releases.txt` in
`fermix-site`) and `fermix upgrade` reach Code's release only through it.
Publish, pin and list it first, and move each of them on to Code's release only
after it. An install that skips it still upgrades, since the first floor-aware
release reads a home Code wrote whether or not it ever ran there, but the
release it had before is older than the target, and going back to that is the
unsupported rollback below.

**`fermix upgrade`'s restore is one of those rollbacks.** When the new engine is
not healthy within ten seconds of the swap, `fermix upgrade` puts `.previous`
back and restarts it (`Fermix.CLI.Upgrade`), on a home the new engine may
already have changed: Code's first start migrates `memory.db` and `coding.db`,
moves the ledger at the harness's first use, and is the slow start. The rule
governs that restore as it governs a rollback by hand: it is supported only when
`.previous` is a release the home's generation and floors satisfy. Today
`fermix upgrade` takes the newest release, with no stop at the first floor-aware
one, and checks nothing before it restores, so an install that goes from a
release before the first floor-aware one straight to Code's can be put back on a
home it cannot read. Making it stop at the first floor-aware release, or ask
`.previous` whether it reads the home before restoring it, is the owner's
decision and is not built.

**What to take from this branch.** The generic commits, by their ids, in this
order. Every commit marked *copy* writes the
settings registry copy (`apps/fermix_core/test/fixtures/settings/registry.json`)
at generation 2, which holds Code's `coding` and `code_briefs` sections: take its
code and tests, and write the copy once more after the last of them from the
failing `settings_generation_test.exs` at generation 1.

- `cb3941f97`: every `memory.db` read names its columns (`Memory.Repo`,
  `named_columns_test.exs`), so an added column never moves an older reader's
  row.
- `cc36a4d8a`: `memory.db`'s floor: the `store_floor` table (migration 86), the
  check before anything is written, and the refusal by name (as
  `Memory.StoreFloor`).
- `f6bb9f0c7`: the settings generation and registry (`Setup.SettingsGeneration`,
  `Setup.SettingsRegistry`), and every settings reader keeping what a newer
  generation wrote. Write the registry copy again from the failing
  `settings_generation_test.exs` at generation 1; `20d8cac5f` (generation 2,
  Code's keys) stays on Code's line, and `cba39af74` (the audit schema snapshot
  the registry staled) is written again on `dev`, not picked.
- `14d179993`: `scripts/release/rollback_target.{py,json}` and their tests, the
  `rollback-rehearsal` job in `release.yml`, and an early text of this rule:
  take the rule's text (*Rollback* above) from this branch's head, not from it.
- `31741ae7b`, `e745e9aee`, `5f8424e4b`, `dbef80d56`: the shared SQL helpers move
  from `Memory.Repo.KeptSql` to `FermixCore.StoreSql` (the home's kept-kind
  receipts stay in `Memory.Repo.KeptSql`), `Memory.StoreFloor` becomes
  `FermixCore.StoreFloor`, and a failed rollback is logged as its store's
  transaction. They touch many of Code's files; take their change to the files
  `dev` has. The target's step calls `FermixCore.StoreFloor.sentence/1`, so the
  rename is part of the release.
- `fe5dc69df`: each store keeps a set of floors and opens only for an engine
  that knows every one of them.
- `fe1ef5418`: `device/history.db`'s floors (migration 3,
  `ComputerHistory.Spool.migration_floors/0`).
- `4f86ce295`: a restore or a move refuses a `memory.db` holding a floor the
  engine does not know.
- `6be9f4c48`, `6d8b3aeae`, `356b576c6`: the tests that name every SQLite file
  the apps open with its rule, hold a `memory.db` floor to `Home.Readable`'s
  `@home_format`, and check each declared floor of 0 against the schema the
  store was released with. Write the three schema copies again from `dev`'s own
  stores.
- `21535d867`: `rollback_target_test.exs` and the release step that checks the
  first floor-aware claim.
- `f01486f1d`: every key a section's reader reads is a key the registry holds.
- `dde6e7113`: the boot's move of this computer's settings stamps the files it
  writes.
- `a4d73f0df`: a newer key written over several lines is put back whole.
- `1e61d91bb` (*copy*): each settings file has its own registry; its copy names
  Code's `coding` and `code_briefs` sections, so a port to a `dev` without Code
  rewrites it.
- `eb1f894eb` (*copy*): a value a newer release accepts is left out and put back,
  not refused.
- `c18f31575`: a line inside a multi-line value is never read as a setting.
- `79f991a33`: the boot moves no setting out of a file stamped above it.
- `daf914855` (*copy*): a newer value comes back over the default a save renders
  for it, and the registry's value domains become guards.
- `b4d2af3ea` (*copy*): a newer coding vendor, cue screen, snapshot sign-in or
  summaries grant is withheld instead of stopping the boot.
- `715717e92` (*copy*): keys checked against each other are withheld and put
  back together.
- `6829615c5` (*copy*): a source with a kind this build refuses is withheld
  whole, the other sources running.
- `1c2863878` (*copy*): a withheld value counts as never chosen (narrow state,
  section off, or a refusal by name).
- `137b340b3`: a newer provider table marked primary stops the boot; its special
  case is replaced by the record in `3e6c899de`.
- `f2961839a` (*copy*): every lax reader's list is its guard's domain, so no
  newer value is dropped unsaid, and the `:refuse` guard.
- `3e6c899de` (*copy*): the record of what a newer key requires, written beside
  the stamp and applied by an older engine.
- `9c4bbdf29`: `released.json`, `scripts/release/settings_released.py` and the
  `preflight` step that refuses an unrecorded generation; the port's release
  pull request records generation 1 with it.
- `c31c647aa`: `raises_memory_floor` in `rollback_target.json`, checked against
  the code.
- `a287f316a`: the opener scan finds `Sqlite3` under another alias and through
  `apply/3`.
- `47a72242e`: the rollback claim reads every store the code declares
  (`FermixTestSupport.DeclaredStores`).
- `d453e3404`: the device stores' schema copies hold each table's SQL, indexes
  and triggers; write the copies again from `dev`'s own stores.
- `e0cbf1005`: a test holds the registry to every section module's own key list.
- `a8e747e83`: a section turned back on over a withheld value stays on.
- `1d515a49b`: the writers that change a settings file in place stamp it.
- `331cf830b`: the rule's text naming every refusal and the record (taken from
  the head, as above).
- `81f64bd90`: the record's entries are inline tables naming each table by
  path, and the settings decoder reads an array of them; its changes under
  `scripts/release/` are the rehearsal's and stay on Code's line.
- `2011b67cf`: a recorded refusal this build cannot find in the file still
  stops it.

`68c516b31`, `482d524ef` and `e29cf12a5` are `coding.db`'s floor on Code's
multi-version store and Code's own floors; they do not apply to `dev`'s store,
and the port below replaces them. The rehearsal's driver, fixtures and
`rollback_rehearsal_test.exs` stay on Code's line, with `a7cb6bad3` and
`dff6bab4d`, which change them: the candidate's fixture reads Code's stores, and
the first floor-aware release rehearses nothing. `f6718a870` (Code's run-time
tables in `memory.db`'s copy) and `14de50814` (the management protocol's sentence
about an engine from before Code) stay on Code's line too.

**Three migration numbers are reserved.** The port gives each floor table the
number it has on this branch, never `dev`'s next free one: `memory.db` 86
(`dev` stops at 78; Code's home tables are 79 to 85), `coding.db` 19 (`dev`'s
store is version 1; Code's ledger move is 2, and Code's other migrations are 3
to 18 and 20) and `device/history.db` 3 (`dev` stops at 2, and takes no other 3
meanwhile). Every store applies the migrations it has not run, whatever its
highest number, so Code's 79 to 85 and 2 to 18 still run on a store that already
holds 86 or 19.
A port that took `dev`'s next number collides with Code's migration of that
number: a store that recorded one never runs the other, and a `coding.db` floor
table numbered 2 would make Code's floor 2 a migration the first floor-aware
release knows, so it would open Code's moved ledger.

**Settings generation 2 is Code's.** The port ships generation 1, and its
release pull request records it. Code's line holds generation 2, its copy with
`code_briefs` and `coding`. A `dev` release between the port and Code's merge
that changes the registry takes the next number neither line uses, 3, and
records it; Code's line then takes a number above every released one when it
merges `dev`. Either way the frozen copy makes a clash fail
`settings_generation_test.exs`, not a home.

**Code the port adds, which nobody has written.** `dev`'s `Harness.MachineStore`
keeps one schema version and opens any `coding.db`, and `dev`'s
`Harness.Ledger.admit/2` writes a one-shot run into `memory.db`'s
`harness_runs` without asking it. The port adds:

- **`coding.db`'s floor.** A migration list (1, `dev`'s schema, and 19, the
  `store_floor` table, both floor 0), `Harness.MachineStore.Sql.migration_floors/0`,
  and the floor check before anything is written to the store, journal mode
  included, in the store process and on each connection of its own: a
  `coding.db` holding floor 2 is refused, `{:store_too_new, "coding.db", 2}`,
  and left unchanged.
- **No one-shot run while `coding.db` is refused.** Admission answers
  `{:error, {:store_unavailable, refusal}}` with the store's refusal, and logs it
  in `StoreFloor.sentence/1`'s words, before it writes anything.
- **No one-shot run where `memory.db` holds Code's ledger fence.** A home
  restored or moved to another computer arrives without the `coding.db` Code
  moved its runs into, so that computer's store opens; the
  `coding_ledger_fence` table in `memory.db` is the home's own mark that they
  moved. Admission answers `{:error, :machine_ledger_required}` whenever that
  table exists, in either phase: the inventory froze when the fence was
  written, so a run admitted after it is lost on the way back even before the
  import commits. M61's step 0 (`47a791637`, on this branch and not on `dev`)
  had this check as `ensure_home_ledger/1` in `Memory.Repo`'s admission
  transaction; Code's later steps removed it with the home ledger.

**The test the port must pass** is the rehearsal's target step
(`fixtures/coding_target.exs`) with the port as the target and Code as the
candidate, before the port is tagged: in a scratch checkout of Code's branch,
point `rollback_target.json` at the port's tag and source commit, and run the
rehearsal by hand as above with the port's app engine as baseline and reader
and Code's as candidate. The target's step must report `coding.db=refused:2`
and print its refusal, and both forward starts must pass. It reads the floors
with plain SQL and calls, beside what `dev` already has, only what the port
provides (`MachineStore.open/1`, `path/1`, `start_link/1`, `Sql.migration_floors/0`;
`ComputerHistory.Spool.open/1`, `path/1`, `migration_floors/0`;
`Ledger.admit/2`; `Repo.insert_message/2`; `StoreFloor.sentence/1`). A target
missing any one of the three pieces fails it: one that opens the moved ledger,
one that refuses the store but admits the run, and one that admits the run on a
computer whose store it opens while the fence stands.

Then set `scripts/release/rollback_target.json` to say the candidate is the
first floor-aware release (the release job checks that claim against the code)
and cut the release as any other. Code's release names it as its rollback
target.

**`v0.22.1` cannot be made a safe target after the fact.** It is not
floor-aware, it refuses three keys Code writes and one dictation writes, and it
cannot safely take over the coding ledger Code moved. Rolling back a home that ran Code to `v0.22.1` is not
supported. If it has to be done: drain as above, set `enabled = false` under
`[fermix_core.harness]` in `config.toml`, and remove by hand `code_briefs` from
`[fermix_core.harness]` in `machine.toml` (only a `dev` build before project
status wrote it, and the next save drops it), `claude_terminal_requests` from
the same table (written the first time a terminal's requests are turned on, which
a release with Code does by itself where Claude Code is installed, and there from
then on, off or on), `coding` from `[fermix_core.computer]` in
`machine.toml` (written by every save of this computer's switches), and
`dictation_backend` from `[fermix_core.transcription]` in `config.toml` (written
when dictation was given a provider of its own), or `v0.22.1` refuses to start.
An engine that does not know `claude_terminal_requests` opens no door and leaves
the plugin in Claude Code, where its script stays silent. Turn the requests off
before going back, or take the plugin out by its name with
`claude plugin marketplace remove fermix-approvals`
(`fermix-<profile>-approvals` for a named profile).
Leave coding off on `v0.22.1`.

## Install paths to walk before announcing

The release rail proves the *artifact*: it is signed, its checksum matches, it runs,
and its packaged shims answer. It cannot prove an *install path* — which world the
binary lands in, what is already on the machine, and which files it then reads.
Every `migrate-to-app` defect that reached an operator was an install path nobody
walked: the verb refused an already-installed application, then refused its own
launcher on PATH, both green in every unit test. Walk these before announcing.

| Install path | What to run | What proves it |
| --- | --- | --- |
| Fresh install, no home | `brew install tezra-io/tap/fermix`, then `fermix setup` on a machine with no Fermix home | Setup completes without a pre-existing home, writes the user launch agent, and `fermix status` and `fermix doctor` both answer from the new daemon |
| Homebrew formula → app, via `fermix migrate-to-app` | `fermix migrate-to-app`, read the plan, then `fermix migrate-to-app --yes` | The plan refuses nothing and names no foreign `fermix` on PATH (the release's own launcher is its own); `--yes` drains the daemon, retires the launch agent, uninstalls the formula, installs the cask, and the app's onboarding reads the handoff journal and keeps the same home |
| Disk image dragged first, formula still present | Drag Fermix.app to `/Applications` while the formula and its launch agent are installed, then `fermix migrate-to-app` | The plan reports the application as already installed and says the cask step is skipped, rather than refusing and sending the operator to an onboarding that refuses back |
| App beside nothing | Install the application on a machine with no formula and no Fermix home, and open it | It onboards with no handoff journal to read and registers its own background service |
| Cask upgrade over a running service | `brew upgrade --cask fermix` on a Mac where the app's background service is registered and its engine is running | The old engine stops, the new app's service starts from the new bundle with no manual toggle, `launchctl print gui/<uid>/io.tezra.FermixPet.agent` shows the job running without a pending requirement refresh, and the app reports the pinned engine of the new version. The 0.1.3 upgrade left the job registered against the old bundle and every spawn of the launcher without a `PATH`; a bundle replaced under a registered agent is its own install path |
| Linux formula | `brew install tezra-io/tap/fermix` on Linux, then `fermix setup` and `fermix migrate-to-app` | The Linux install works unchanged and the macOS-only verb refuses with a sentence (`not_macos`), not a crash |
| Linux package, by the installer | `curl -fsSL https://fermix.ai/install \| sh` on a Debian or Ubuntu machine and on a Fedora one, each logged in as an ordinary account with a terminal | The installer names the package and the package manager it chose, asks for the account's password through `sudo`, and `fermix setup` then runs as that account with the terminal as its input. `fermix service status` reports `aligned` with the unit marked `(package)`. Run a second time it says the latest release is already installed and downloads nothing |
| Standalone → Linux package | The same command on a machine whose account still has an earlier standalone `fermix` first on `PATH` | The package installs, the installer names the earlier binary and the page that moves it, and starts no setup |

A CLI verb that inspects PATH, the process environment, or the account's files also
needs a step in `scripts/release/verify_standalone.sh` that runs it from the staged
artifact, so the packaged world is exercised by the rail and not only by hand.

## Linux packages

The same tag that builds the four standalone binaries builds four Linux packages:
a `.deb` and a `.rpm` for `linux_x86_64` and `linux_aarch64`. They carry the same
Burrito-wrapped engine, stamped `linux_package` rather than `standalone`, plus the
vendor systemd user unit, a bundled `cosign`, shell completions, a man page, the
archive documentation and `/usr/share/fermix/engine.json`.

**What the rail does.** `release.yml`'s `linux-packages` job runs
`scripts/release/build_linux_packages.sh` for both targets; `sign-candidate`
cosign-signs all four package files beside the binaries and generates
`releases.json` (which now carries a `packages` object per target);
`verify-candidate` and `verify-published` each install all four — the debs on the
`ubuntu-24.04` and `ubuntu-24.04-arm` runners, where the whole
`service install` → `status` → `uninstall` transaction runs against a home whose
path contains a space and a percent character, and the rpms inside a `fedora:41`
container, where there is no user service manager and `service status --json`
must answer the structured `user_manager_unreachable` error. On each deb both
jobs also make the check an Always On server's update makes
(`scripts/release/verify_update_signature.sh`, which runs first-boot.sh's own
`release_signature_holds` with the cosign that deb ships and a fresh Sigstore
cache), so a release whose packaged cosign refuses its own signature stops
before any server is asked to take it. `stage-release` attaches the packages
to the draft.

**The installer, and the one job that runs after publishing.** `scripts/install.sh`
is what `https://fermix.ai/install` serves. On Linux with apt, dnf or zypper it
installs the package; everywhere else, and with `--standalone`, it installs the
standalone binary. With `--always-on` it runs the release's Always On server
script instead (`fermix_always_on.sh`, which every release from 0.20.0 on
publishes and signs as a byte copy of `packaging/cloud/first-boot.sh`), with
`--version` naming that release and every other argument passed on unread.
It trusts one document: the digest table fermix.ai serves at
`https://fermix.ai/install/releases`, which the site writes only after checking
every file's cosign signature against the tag's release-workflow identity and
hashing the file itself. The table is plain lines, read with awk:

```
format 1
latest <version>
<version> <sha256> <file>
```

with one row per file the installer fetches, of every pinned release: the four
standalone binaries (`fermix_<os>_<arch>`), the four packages (`fermix_<version>_<amd64|arm64>.deb`,
`fermix-<version>-1.<x86_64|aarch64>.rpm`) and the Always On server script
(`fermix_always_on.sh`). The installer builds the download
address itself (`https://github.com/tezra-io/fermix/releases/download/v<version>/<file>`),
never reads GitHub's `releases.json`, `.sig` or `.pem`, and refuses before any
download, `sudo` or package manager when the table cannot be fetched, its first
line is not `format 1`, it names no `latest`, the release or this machine's file
(with `--always-on`, the server script) has no single row, or the download does
not match it. `test_install_sh.py` holds
those refusals, and runs the installer over the table `build_install_table.sh`
really writes.

A new release is therefore invisible to the installer, Linux packages, standalone
installs and Always On first boots and updates alike, until the site pins
it (below). The installer downloads from the public release URLs, which a draft
does not have, so `release.yml`'s `installer` job runs after `promote` against a
table the rail builds itself: `scripts/release/build_install_table.sh` checks the
nine files the installer fetches from the signed candidate with cosign against
the tag and hashes them, and `scripts/release/verify_installer.sh` runs the repository's
installer with a `curl` stand-in that answers `https://fermix.ai/install/releases`
from that table and passes every other address to the real curl. It requires
that the installer chose the package, checked it against the table, left the
package database and `fermix --version` naming the release, and changed nothing
on a second run: the debs on the two Ubuntu runners through `sudo`, the rpms as
root inside `fedora:41`. On the deb rows it then runs `--always-on` without
`sudo`, which must check the published server script against the table and
stop at the script's first refusal, that the account is not root. Nothing waits on that job. A red one means the
installer is broken for a release that is already out: fix the installer and
re-serve it, because the release itself cannot be replaced.

**Serving it.** `fermix-site` vendors the script as `src/installer/install.sh`,
byte for byte, and `src/config/installer.ts` there pins its sha256 and the
engine commit it came from (a test holds the two together); the served copy is
never edited in the site repository. The site's `/install` route answers by
what asks: `curl`, `wget` and `sh` receive the script, and a browser is sent to
the install page, so check the copy with `curl` and never by opening the address.
Each release also needs its digests pinned: in the site checkout, with `cosign`
on `PATH`, `node scripts/pin-engine-release.mjs vX.Y.Z` downloads the nine
files the installer fetches with their `.sig` and `.pem` from the published release,
verifies each against the tag's release-workflow identity, hashes it, and adds
the rows to `src/config/engine-releases.txt`, moving `latest` only forward; any
failure leaves the file unchanged. That file is what `/install/releases` serves.
It is cumulative, so an Always On server can still install any release it
lists; pinning an older release adds its rows without moving `latest`.
Each app release then adds one row of its own, in the same site change that
copies its appcast (the Mac app) or pins its packages (the Linux app,
`node scripts/pin-linux-release.mjs vA.B.C`):
`node scripts/pin-app-release.mjs macos vA.B.C` for the Mac app,
`node scripts/pin-app-release.mjs linux vA.B.C` for the Linux app. It adds
`app <engine_version> <system> <app_version>`, saying that app release is
published and which engine release it carries, which `FermixCore.Home.Releases`
reads to choose the release an Always On server may install; the installer
skips the row. The script needs `cosign` on `PATH` and `gh` signed in to an
account that can read the app's repository, which is private: it verifies every
file the app release published on `download.fermix.ai`
against the app's release workflow for that tag and its commit, then reads the
engine release the app pins at that commit, which must already be pinned here,
so pin the engine release first. Any failure leaves the file unchanged.
Before the site deploys:

```sh
cmp scripts/install.sh ../fermix-site/src/installer/install.sh
```

and once it has:

```sh
curl -fsSL https://fermix.ai/install | cmp - scripts/install.sh
curl -fsSL https://fermix.ai/install/releases | awk -v v=X.Y.Z '$0 == "latest " v || $1 == v'
```

The second command must print `latest X.Y.Z` and nine rows; then walk the
Linux package row of the install paths above against the served installer.

**The order matters.** The installer refuses a release the table does not list,
so until the site's pin of a release deploys, `curl -fsSL https://fermix.ai/install | sh`
keeps installing the previous `latest`, and `--version X.Y.Z` for the new one
(an Always On server set up at that release) stops with `lists no release
X.Y.Z`. Pin each release in the site pull request that follows it. A change to
what the installer reads deploys only together with, or after, the table it
reads: an installer ahead of its table refuses every machine.

**The server leads, and what a release owes its computers.** An Always On
server updates on its own (`fermix-update`, written by
`packaging/cloud/first-boot.sh`): every five minutes it installs the newest
release eligible for its home, which `fermix home status --json` answers as
`update.eligible` (and as `update_ceiling`, the field a script written by an
older first boot reads). A release is eligible once the table carries an `app`
row for it for the system of each computer that keeps the home's backups, so
the order of a release is: the engine is tagged and pinned on the site; the Mac
app that pins it is published and its `app` row deploys, at which point servers
take the engine within five minutes; the Linux app follows whenever it is
ready. Nothing waits for an owner to install an app. An engine release with no
`app` row reaches no server, which is the safe side: check
`curl -fsSL https://fermix.ai/install/releases | awk '$1 == "app"'` after the
app's site change deploys. The server installs a release's package only
when the table's digest and the release workflow's cosign signature agree
(its `.sig` and `.pem` on the GitHub release, checked with the package's own
cosign), never through the site's installer. After each install it fetches
that release's `fermix_always_on.sh`, checks it the same two ways and lets
it rewrite the update script, so a change to `fermix-update` reaches existing
servers with the release that carries it; keep `--update-script-only` and the
`update_ceiling` field working for as long as any server may still run an
older script. On the server, `sudo fermix-update --release X.Y.Z` is the same
update by hand: it refuses a release below the installed one, one the table
does not list, and one that is not eligible unless `--ahead-of-apps` is given.

Computers are clients with a window, counted in minor versions
(`FermixCore.Computers.Versions`): the server serves a computer on its own
minor version or up to two behind, and a computer further behind keeps its
settings only. Every release therefore owes the two minor versions before it:

- a wire change (mobile, companion, management) is additive first, so the
  server understands the old form and the new, and the old form is removed
  only once the window has passed it;
- the companion protocol's `min_version` is never raised above the version
  the release two minor versions back speaks, and a client newer than the
  daemon is served the daemon's newest through
  `client_hello.min_protocol_version` (`priv/companion/PROTOCOL.md`,
  *Versioning*), so each app keeps speaking the versions inside the window;
- `home.status` and the settings rows only gain optional fields, since an
  older app reads a newer server's answers.

A restore, Restore here, a move and a move back read a home by its **format**,
never by the engine that wrote it (`FermixCore.Home.Readable`, M97 D16): an
engine reads a home of its own home format or an older one. Eligibility waits
for a published app that reads the home a release writes, not for its install,
so a release that keeps the format needs no new app, and one whose change
raises `@home_format` (the module says when) waits for the apps that carry it.
The release table names each release's format in a `home_format
<engine_version> <home_format>` row; once one release has a row, every newer
one needs its own, or the server refuses the table and installs nothing.

**The version rule, and what it costs.** Neither package may carry a Debian
revision or an rpm epoch, because `fermix-desktop`, which carries the engine
itself, declares `Provides: fermix (= <v>)` beside its conflict with `fermix`,
and a version must mean the same thing in both package families. The
build script refuses a version containing `-` or `:` before it builds anything,
so **a prerelease tag produces no packages at all**. One consequence is worth
stating: nFPM's rpm packager defaults an empty `release` to `1`, so the rpm is
`fermix-<version>-1.<arch>.rpm` while the deb is `fermix_<version>_<arch>.deb`
with no revision. That asymmetry is harmless — an rpm `=` relation on a version
matches any release — but it is the reason a packaging-only fix is published as
the next version rather than as a revision of the current one: nFPM's `release`
is a single top-level field, so the two families cannot be given different
revisions from one configuration anyway.

**Building one locally.** On Linux, with `patchelf`, `zig` and `xz` present:

```sh
FERMIX_BUILD_ID=local-1 FERMIX_BUILD_SOURCE_COMMIT=$(git rev-parse HEAD) \
  scripts/release/build_linux_packages.sh linux_x86_64 <version> packaging/linux/out/packages
```

On a Mac, or to reproduce the release toolchain exactly, add `--container`: the
build runs inside `packaging/linux/docker/Dockerfile.build`, which pins the same
OTP, Elixir and Zig the release job uses. Add `--dev` to build the working tree
instead of the exact committed tree; it stamps the build id `dev-<sha>-dirty`,
and its packages are for testing only. A branch build with no tag is also a
workflow: `linux-packages.yml` runs on `workflow_dispatch` and on pull requests
that touch the packaging surface, and uploads the packages as artifacts.

**Verifying one by hand.** `scripts/release/verify_linux_package.sh <package>
deb|rpm <version>` is the same script the rail runs. The deb path needs
`RUNNER_TEMP` set to a writable directory and `sudo`; the rpm path needs Docker.

**The loader store.** Every packaged engine's ELF interpreter names
`/var/lib/fermix/runtimes/<digest>/libc-musl.so`, which the package's postinstall
materialises from `/usr/lib/fermix/runtime-payload/libc-musl-<digest>.so` after
verifying the digest. Nothing removes it, including on purge, because a release
that is still running opens it every time it spawns a helper. Say so in the
release notes when the loader digest changes.

**The typed CLI export is a vendoring obligation.** `apps/fermix_core/priv/cli/`
holds `CONTRACT.md` and one golden per published `--json` result. A graphical
Linux client vendors that directory the way `fermix-macos` vendors
`priv/management/`, so the order is the same: land the engine change with its
regenerated goldens, release the engine, re-vendor in the client repository,
then release the client. Adding a field is safe for a client already in the
field; removing or repurposing one is not, and changes the envelope's
`schema_version`.
