# Default application root

Base commit `2657991`. Rust reference `3c7ee38`, read with `git show`. This
design comes from reading source. No build, test, Lean or Quint run was made
while writing it.

## 1. Verified gap

### Rust behaviour

| Subject | Reference (`3c7ee38`) | Behaviour |
| --- | --- | --- |
| Application root | `src/composition/env.rs`, `capture_from_env` | Always `$HOME/.noko/nokoapp`. No environment variable or `config.toml` key moves it. A missing or invalid HOME fails closed, exit 2 |
| Config keys | `crates/foundation/noko-cliargs/src/config_paths.rs` | Move database, artifact, event and web auth paths only |
| Provider, model | `src/commands/catalog.rs:189` | Registry below the application root. An absent file means defaults |
| Mesh | `src/commands/mesh.rs:164` | `<app>/mesh/mesh.sqlite`. `NOKO_MESH_ROOT` does not exist in Rust |
| Memory | `src/commands/maintenance/memory.rs:70` | `--memory-root`, else `<app>/memory`. `retire-history` needs an explicit absolute root |
| Doctor | `src/commands/maintenance/doctor.rs` | No location flag |
| Config | `src/commands/config.rs` | Works on `config.toml` |

### Odin today

| Command | Evidence | State |
| --- | --- | --- |
| `provider list/show/add/update/refresh/remove` | `odin/cmd/noko/providers_cli_darwin.odin:91`, final check `if .Root not_in a.seen \|\| .Name not_in a.seen {return}` | **Gap.** Usage error without the pair |
| `model list/show` | `odin/cmd/noko/model_cli_darwin.odin:38`, `model_main` | **Gap.** Works without the pair but shows built-ins only, so a default registration would be invisible |
| `doctor` | `odin/cmd/noko/local_args.odin:59`, check `if local && (!a.have_root \|\| !a.have_name) {return}` | **Gap.** Usage error without the pair |
| `mesh *` | `odin/meshcli/run_darwin.odin`, `process_main` and `run` | **Gap.** An unset `NOKO_MESH_ROOT` is refused with `ROOT_ERROR` |
| `memory *` | `odin/memoryrecords/store/store_darwin.odin:91-94,119,182`, `fs_darwin.odin:97-172` | **Already works.** Its private walker is the policy to share |
| `config path/show/init/validate/set` | `odin/cmd/noko/config_file_darwin.odin`, selected in `local_main` | **Already works** on `config.toml`, as in Rust |

The brief is therefore outdated for memory and flagless config. Memory only
moves to the shared package with no behaviour change. Config gets acceptance
coverage and no functional change.

## 2. User journey

With only HOME set to a private directory:

```
noko provider list                          # built-ins, revision 0, HOME still empty
noko provider add --id work --driver codex --custom-model m1 --expected-revision 0
noko provider list --output json            # revision "1", includes work
noko model list                             # includes m1
noko doctor                                 # reports the default profile
noko mesh peer list                         # empty, creates nothing
noko mesh init --env-id local --role main --tailscale-socket /path/sock
noko memory save ...                        # as today
noko config init                            # config.toml, as today
```

The same data is reachable with the explicit spelling
`--profile-dir "$HOME/.noko/nokoapp/profiles" --profile default` and
`NOKO_MESH_ROOT="$HOME/.noko/nokoapp"`.

## 3. Resolution rules

| Area | Path |
| --- | --- |
| App (mesh root) | `$HOME/.noko/nokoapp` |
| Profiles (profile ROOT) | `$HOME/.noko/nokoapp/profiles`, NAME `default` |
| Memory | `$HOME/.noko/nokoapp/memory` |

Precedence is explicit location first, then `$HOME/.noko/nokoapp`. The explicit
location is the flag pair, `--memory-root`, or `NOKO_MESH_ROOT` for mesh. There
is no new environment variable, and `config.toml` has no influence, as in Rust.

- The profile pair defaults as a unit. A lone `--profile-dir` or `--profile`
  stays usage, exit 2. Existing tests pin this.
- `NOKO_MESH_ROOT` set to an empty or relative value keeps today's refusal.
  Only an unset variable selects the default.
- `provider serve`, `environment *` and `config *` with profile flags keep
  requiring the pair.
- `nokoapp/profiles/default` does not collide with web scopes:
  `odin/webhost/files_darwin.odin:92-160` uses `nokoapp` itself for web scope
  `default` and skips `profiles` in its inventory.

## 4. Invariants

1. **Explicit wins.** With an explicit location, HOME is not used to locate
   storage and nothing below it changes.
2. **Reads create nothing**, including refused and usage-rejected commands.
3. **Writes create only** `.noko`, `nokoapp` and then `profiles/default`,
   `memory` or `mesh`, each 0700 and owned by the effective user, plus the
   files their stores already create.
4. **Rejected first provider writes create nothing.** The pure check runs
   against the empty snapshot before any directory is made.
5. **Admission.** HOME must be absolute, canonical (`realpath` equal), owned by
   the effective user and without group or other write bits. Every component
   below it is opened without following links and must be a directory, exactly
   0700, owned by the effective user. Modes of existing directories are never
   repaired.
6. **No downgrade.** An unsafe or damaged default is an error, never an empty
   or built-in view.
7. **Fences stay.** `--expected-revision` remains required. The first provider
   write uses `0`. Rust has no fence, but dropping it would lose the stale
   writer guarantee, so no default is added.
8. **One implementation** of the suffix and the walk for all four callers.

Consequence of rule 5: an existing `.noko` or `nokoapp` with mode 0755 is
refused, as memory does today. This includes flagless `model list`, which so
far ignored HOME. The remedy is `chmod 700` by the user.

## 5. Package `odin/approot`

Imports `core:` only. It never reads the environment. HOME is read at the
binary boundary in `odin/cmd/noko` and in `meshcli.process_main`.

`approot.odin`, pure and portable:

```odin
package approot

// Test-only. Empty in every shipped build.
MUTANT :: #config(APPROOT_MUTANT, "")

PROFILE_NAME :: "default"
MAX_PATH :: 1024

Area :: enum u8 {App, Profiles, Memory}
Status :: enum u8 {Ready, Absent, No_Home, Unsafe, IO}
Choice :: enum u8 {Explicit, Default, No_Home}
Presence :: enum u8 {Absent, Unsafe, Private}
Step :: enum u8 {Enter, Make, Stop_Absent, Refuse}

// Facts of an opened directory. mode is the full 16-bit st_mode.
Facts :: struct {mode, uid, euid: u32}

// Explicit location, else HOME. An empty home counts as unset.
choose :: proc "contextless" (explicit: bool, home: string) -> Choice

// Path of an area, written into buf and borrowed from it. No IO. ok is false
// for an empty, relative, "/" or slash-terminated home, a NUL byte, a result
// over MAX_PATH bytes, or a short buf.
locate :: proc "contextless" (home: string, area: Area, buf: []u8) -> (path: string, ok: bool)

home_private :: proc "contextless" (f: Facts) -> bool      // mode & 0o170022 == 0o040000, uid == euid
component_private :: proc "contextless" (f: Facts) -> bool // mode == 0o040700, uid == euid
component_step :: proc "contextless" (p: Presence, create: bool) -> Step
```

| Presence | `create=false` | `create=true` |
| --- | --- | --- |
| Absent | Stop_Absent | Make |
| Unsafe | Refuse | Refuse |
| Private | Enter | Enter |

`open_darwin.odin` (`#+build darwin`):

```odin
// Walk to an area. fd is owned by the caller and valid only on Ready,
// otherwise -1.
open :: proc(home: string, area: Area, create: bool) -> (fd: i32, status: Status)

// open, then close.
admit :: proc(home: string, area: Area, create: bool) -> Status
```

`open` is the code of `open_home`, `open_component` and `open_ambient` in
`odin/memoryrecords/store/fs_darwin.odin:97-172`, driven by the pure decisions:

- Empty home gives No_Home. A failed `locate` gives Unsafe.
- ENOENT on `openat` is Absent. Any other open failure is Unsafe.
- Make uses `mkdirat` 0700 and tolerates EEXIST. Any other failure is IO. The
  directory is reopened without following links. `fchmod` 0700 runs only on a
  directory this call made. The facts are then checked like any other.
- Every descriptor is closed on every path except the returned one.

Status mapping at the callers:

| Status | Provider, model | Doctor | Mesh | Memory |
| --- | --- | --- | --- | --- |
| No_Home | `bad_locator`, exit 2. Model: built-ins | `bad_locator`, exit 2 | new message, exit 1 | `.Unsafe` |
| Unsafe | `unsafe`, exit 1 | root `unsafe`, exit 1 | existing "not private" text, exit 1 | `.Unsafe` |
| IO | `io_error`, exit 1 | `io_error`, exit 1 | existing "io failed" text, exit 1 | `.Io` |
| Absent | fresh profile | root `missing`, exit 1 | empty store | existing absent answers |

The stores repeat their own admission after `admit` closes its descriptor, so a
directory swapped in between is still checked by `localconfig` or `meshstore`.
`localconfig` also refuses ACLs. If HOME hands down an ACL, the first write can
leave empty private directories behind and then fail with `unsafe`.

### Dependencies

`odin/approot` is required by `odin/cmd/noko`, `odin/meshcli` and
`odin/memoryrecords/store`. It imports none of them. `odin/localconfig`,
`odin/providers`, `odin/providers/store` and `odin/meshstore` are unchanged and
do not import it.

## 6. Command behaviour

### Provider

New file `odin/cmd/noko/default_profile_darwin.odin`, package `main`:

```odin
// HOME, empty when unset. Borrowed from the environment.
process_home :: proc() -> string

// Locator of the default profile. No IO.
default_profile_locator :: proc(home, actor: string) -> (lc.Locator, pv.Reason)

// provider_apply for the default profile, including the fresh state.
default_provider_apply :: proc(home: string, scope: ^Provider_Scope, cmd: ^pv.Command, out: ^pv.Snapshot) -> pv.Reason
```

`default_provider_apply`:

1. `approot.admit(home, .Profiles, false)`. Map No_Home, Unsafe and IO.
2. **Fresh** means status Absent, or Ready with
   `!lc.root_adopted(root)` and
   `lc.diagnose(&scope.loc).status[.Profile] == .Missing`.
3. Not fresh and a read: return `provider_apply`.
4. Fresh: set `cmd.grant` and `cmd.expected` from the scope, clear `out`, and
   run `pv.precheck(out, cmd)`. Return any refusal with `out` cleared. For a
   read, return the zero snapshot: revision 0 and built-ins.
5. Any write that gets here:
   - If fresh, `approot.admit(home, .Profiles, true)` must be Ready.
   - If fresh, or `lc.inspect` returns `.Missing`, call `lc.init`. Accept
     `.None` and `.Exists`. Map `.Busy`, `.Unsafe`, `.Uncertain` and `.Invalid`
     to the reasons of the same name, anything else to `.IO`.
   - Return `provider_apply`, which checks the fence again under the lock.

The `lc.inspect` branch heals a profile whose first writer stopped between
creating the directory and publishing its settings. An explicit pair keeps
today's `missing` error. A read in that short window also reports `missing`.

Concurrent first writers with revision 0: exactly one commits. A loser reports
`stale_revision` (3) or `busy` (1).

### Model

With neither flag, `approot.choose` decides. Default goes through
`default_provider_apply` with a List command and actor `local`. No_Home keeps
the built-in view without storage access. A lone `--actor` stays usage. This
replaces the rule "Never infer a profile from HOME" in
`docs/migration/noko-model-list-and-show.md:178`.

### Doctor

With neither flag, use the default locator. `doctor` never creates.

- If `approot.admit(home, .Profiles, false)` is Unsafe, report Root `unsafe`,
  Profile, Settings, Run_Store and Artifact_Root `unchecked`, not ready.
  `lc.diagnose` alone would report `missing` when `.noko` is 0755 and empty.
- Otherwise use the existing report.
- For the default profile, Missing on Root, Profile or Settings advises
  `created by the first noko provider change`. The current advice
  `run: noko config init` would write `config.toml` instead. Advice for an
  explicit pair stays byte-identical.

A default profile created by a provider write has no run store, so `doctor`
stays `not_ready` until the user creates that directory, as for any profile.

### Mesh

`process_main` calls `approot.choose(root != nil, home)`. Explicit passes the
value, even an empty one, to the existing `run`, which stays unchanged in
signature and behaviour. Default and No_Home call the new

```odin
run_default :: proc(args: []string, s: Streams, home: string, options: serve.Options = {}) -> int
```

which parses first, then calls
`approot.admit(home, .App, create = req.action == .Init)`.

- Ready: `execute` with the located path.
- No_Home: `noko: error: mesh needs NOKO_MESH_ROOT or a HOME directory`.
- Absent answers exactly as an existing root without a mesh store:

| Action | Result |
| --- | --- |
| peer list, nodes, telemetry | empty rendering, text and JSON, exit 0 |
| delegate-policy show | one newline, exit 0 |
| peer remove | silent, exit 0 |
| peer add | `refusal_message(.Not_Initialized)`, exit 1 |
| delegate-policy set | `refusal_message(.Not_Enrolled)`, exit 1 |
| serve | `mesh is not configured` through `serve.refusal_text(.Not_Configured)`, exit 1 |

### Memory

`execute_ambient` and `serve_ambient` use `approot.locate` and `approot.open`.
Remove `AMBIENT_SUFFIX`, `AMBIENT_PARTS`, `open_home`, `open_component` and
`open_ambient`. Keep `private_dir`, which `open_root` uses. The 1024 byte root
bound, the lock and all twelve ambient verbs stay as they are.

## 7. Files

Add:

- `odin/approot/approot.odin`, `odin/approot/open_darwin.odin`
- `odin/approot/approot_test.odin`, `odin/approot/open_darwin_test.odin`
- `odin/approot/proofs/AppRoot.lean`
- `odin/cmd/noko/default_profile_darwin.odin`
- `tests/default_root/check.py`, `tests/default_root/cli_check.py`

Change:

- `odin/cmd/noko/providers_cli_darwin.odin`, `model_cli_darwin.odin`,
  `local_args.odin`, `local_main.odin`
- `odin/meshcli/run_darwin.odin`, `odin/meshcli/parse.odin` (usage text only)
- `odin/memoryrecords/store/store_darwin.odin`, `fs_darwin.odin`
- `tests/meshlocal/cli_check.py` (one expectation), `tests/model_list/check.py`
  (canonical HOME)
- `mise.toml`, `docs/migration/noko-model-list-and-show.md`,
  `docs/migration/noko-mesh-local-management.md`

Do not change `odin/cmd/noko/main.odin`: `tests/meshlocal/check.py` compares
its lines with HEAD, and no route changes. Do not change `odin/meshstore`,
`odin/localconfig` or `odin/providers`.

Unit test counts pinned by existing gates: providers 7, providers/store 7, four
named command tests, modelcatalog 10, memoryrecordcli 7. Add unit tests only in
`odin/approot`.

## 8. Lean and Quint

Lean, `odin/approot/proofs/AppRoot.lean`, models `choose`, `component_step` and
a walk as a fold over a list of presences:

- `explicit_wins`: an explicit location is chosen for every home.
- `read_never_makes`: with `create = false` no step is Make.
- `unsafe_never_enters`: Unsafe gives Refuse for both values of `create`.
- `walk_ready_all_private`: a walk without creation is Ready only if every
  component is Private.
- `walk_read_makes_zero`: a walk without creation makes zero directories.

No `sorry`, `admit`, new axiom or `native_decide`. The proof covers the
decisions, not the Odin code or the filesystem. The exhaustive table tests link
the Odin procedures to the same tables.

No Quint model. The slice adds no persistent state machine. The provider,
profile, memory and mesh models already cover the stores, and their replays run
in the existing gates.

## 9. Acceptance

### Unit tests, `odin/approot`, exactly 6

1. `choose_prefers_the_explicit_location`: all four combinations.
2. `locate_joins_only_admitted_homes`: literal expected paths for three areas,
   refused spellings, the 1024 and 1025 byte limits, a short buffer.
3. `component_steps_follow_the_table`: all six rows, written out.
4. `private_facts_check_kind_mode_and_owner`: a foreign uid, 0755, 0701, 0770,
   a regular file, setgid.
5. `walk_reads_create_nothing`: a private temporary HOME, all areas Absent,
   directory still empty.
6. `walk_creates_private_directories_once`: under umask 0777, exact 0700 modes,
   a second call reuses them, and a 0755 component is refused unrepaired.

### Process tests, `cli_check.py NOKO SCRATCH`

Each case has a fresh private HOME below a resolved SCRATCH, a clean
environment and a tree snapshot of path, type, mode, link target and content.
Expected paths, modes and outputs are literals in the test. The test reads the
SQLite files with Python's `sqlite3`.

| # | Case | Independent expectation |
| --- | --- | --- |
| A | Fresh reads: provider list/show, model list/show, doctor, all mesh reads, memory load/search/metadata | Tree unchanged. Provider revision `"0"` and literal built-in ids. Doctor exit 1 |
| B | First provider add | Exit 0. New directories are exactly `.noko`, `.noko/nokoapp`, `profiles`, `default`, all 0700. Every file is 0600 and includes `settings` and `providers.db` |
| C | After B: list, model list, update, refresh, remove | Revisions 1, 2, 3, 4. `m1` appears in model list. The explicit pair prints the same bytes |
| D | Rejected first writes: revision 1, reserved id, bad driver, unknown update or remove target | Exits 3, 1, 2, 1. HOME empty |
| E | Mesh with the default | `init` creates only `.noko`, `nokoapp`, `mesh` (0700) and 0600 files. `mesh_config` holds the given env and role. Add, list and remove work |
| F | Mesh Absent table | Every row equals the literal result, and also the bytes from an explicit empty 0700 root |
| G | Explicit location, with an unsafe HOME and with a populated default | Explicit data only. HOME unchanged |
| H | HOME unset, empty | Provider and doctor exit 2, mesh exit 1 with the new text, model prints built-ins |
| I | HOME relative, trailing slash, symlinked, missing, 0770, 0702, and `/usr` (canonical but foreign-owned) | Refused, nothing created. Skip `/usr` only with a printed reason when run as root |
| J | `.noko`, `nokoapp`, `profiles`, `default`, `memory`, `mesh` each as a symlink, 0755 directory and regular file | Each command that uses the component exits 1, tree and link target unchanged |
| K | Lone `--profile-dir`, `--profile`; lone `--actor` for model; `provider serve` without the pair; missing `--expected-revision` | Exit 2, HOME empty |
| L | Empty and relative `NOKO_MESH_ROOT` | Old message, HOME empty |
| M | Eight concurrent first adds with distinct ids | One exit 0. The others print `stale_revision` or `busy`. Final revision 1 holds only the winner |
| N | Default profile directory without settings | Read reports `missing`. A write with revision 0 succeeds |
| O | Memory: save, load, `retire-history` without a root | Directories as in B but `memory`. Retire is refused |
| P | Config: path, init, show, validate without flags | `HOME/.config/noko/config.toml`, 0600, and no `.noko` |

Case J for `default` applies to provider, model and doctor. For `mesh` it
applies to mesh commands only.

### Mutation controls

`check.py` builds each mutant as a debug noko with
`-define:APPROOT_MUTANT=NAME` and runs `cli_check.py`. The run must fail, and
its output must name the case below. A build failure does not count.

| Mutant | Change in `approot.odin` | Must fail in |
| --- | --- | --- |
| `read_creates` | `component_step(.Absent, false)` returns Make | A |
| `accept_mode` | `component_private` ignores the permission bits | J |
| `env_ignored` | `choose` ignores `explicit` | G |

`cli_check.py` stops at the first failing case and prints
`FAIL case X: ...` on stderr, so the reason can be matched. The order is A to P.

## 10. mise task

Add after `verify:mesh-local`:

```toml
[tasks."verify:default-root"]
description = "Verify the shared default application root: package boundaries, portability, Lean, checked unit tests, mutation controls and the real debug and speed noko CLIs"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
python -B tests/default_root/check.py
'''
```

Add `"verify:default-root"` to `[tasks.test] depends` directly after
`"verify:mesh-local"`. Remove nothing.

`check.py` follows `tests/memory_defaults/check.py`: evidence in a new
directory under `.raven`, complete logs, scratch in `RAVEN_RUN_DIR`. In order:

1. `deps.py odin/approot` forbidding `vendor`, `odin/cmd`, `odin/localconfig`,
   `odin/providers`, `odin/meshstore`, `odin/meshcli` and
   `odin/memoryrecords`. `deps.py` for `odin/cmd/noko`, `odin/meshcli` and
   `odin/memoryrecords/store` with `--require odin/approot`.
2. Source rules. `odin/approot` contains no `getenv`, `core:os` or `core:net`.
   `approot.odin` contains no `core:sys` or `foreign`. The literal `"nokoapp"`
   and the suffix `.noko/nokoapp` do not occur in the non-test code of
   `odin/meshcli`, `odin/memoryrecords/store` or the four changed
   `odin/cmd/noko` files, except in help text.
3. `odin check odin/approot -no-entry-point -vet -target:linux_amd64`.
4. The banned-word scan and `.raven/raven lean prove` for the proof.
5. Unit tests in `none` and `speed` with fatal bad memory, one thread and
   exactly 6 tests.
6. Debug noko with `odin build`, speed noko with
   `python -IB scripts/noko_artifact.py build -- odin build ... -o:speed`, then
   `cli_check.py` on both.
7. The three mutants.

## 11. Implementation instructions

1. Run `mise run noko:raven`. `.raven/raven` does not exist in this checkout.
2. Write `odin/approot/approot.odin` with the API and tables of section 5. Put
   the three `when MUTANT == ...` branches in `component_step`,
   `component_private` and `choose` only.
3. Write `open_darwin.odin` by moving the memory walker. Keep its error order
   and its rule never to repair an existing mode.
4. Add the six unit tests. Restore the umask with `defer` in test 6. Create
   fixtures below TMPDIR and resolve them with `realpath`.
5. Write the Lean proof and run `.raven/raven lean prove` on it.
6. Switch the memory store. Compute the root with `locate` into a 1024 byte
   buffer that outlives the call, since `cmd.root` borrows it. Replace
   `open_ambient` with `open(home, .Memory, action == .Create)`: Ready is
   present, Absent is not present, IO is `.Io`, anything else is `.Unsafe`. Run
   `mise run verify:memory-records` and `mise run verify:legacy-memory`.
   Neither test may change.
7. In `provider_parse`, replace the final pair check with: refuse if exactly one
   of Root and Name was seen; refuse if neither was seen and the verb is Serve.
   In `provider_main`, use `approot.choose(.Root in a.seen, process_home())`.
   Explicit keeps the current path. Default uses `default_profile_locator` and
   `default_provider_apply`. No_Home is `provider_fail(.Bad_Locator)`.
8. Write `default_profile_darwin.odin` as in section 6.
   `default_profile_locator` calls `approot.locate`, then the existing
   `provider_resolve`, so the actor check stays. A failed `locate` on a
   non-empty HOME is `.Unsafe`.
9. In `model_main`, leave `model_parse` alone and add the default branch.
   Report every refusal through `model_fail(pv.reason_text(r), pv.reason_exit(r))`.
10. In `parse_local`, refuse exactly one of the two flags, and refuse neither
    unless `a.op == .Doctor`. In `local_main`, resolve the default locator for
    that case. No_Home is `fail_lc(a, .Bad_Locator)`. Extend `do_doctor` and
    `advice` with a `defaulted: bool` parameter as in section 6.
11. In `meshcli`, split the parse and usage part of `run` into a private
    procedure used by `run` and `run_default`. `run({"serve"}, ..., "")` must
    still print `ROOT_ERROR`. Sources may not mention `core:os`, `core:net`,
    `/tmp`, `/Users` or `/Volumes`.
12. Update the help text. `PROVIDER_HELP`: the pair is optional except for
    `serve`, the default is `HOME/.noko/nokoapp/profiles` and `default`, and the
    first change uses revision 0. `HELP_DOCTOR`: the pair is optional.
    `MODEL_USAGE`: keep the grammar line. Mesh `USAGE`: add one line naming
    `NOKO_MESH_ROOT` and the default. Keep each first line starting as it does.
13. In `tests/meshlocal/cli_check.py:153`, replace the unset-root refusal with
    exit 0, empty stdout and stderr. Keep the `"relative"` line and the final
    check that HOME is empty. This is the only expectation that changes.
14. In `tests/model_list/check.py`, resolve `self.home` with
    `os.path.realpath`, as the file already does for `self.root`. The default
    refuses a HOME that is not canonical, and the run directory may be reached
    through a link.
15. Write `cli_check.py`, then `check.py`, then the mise task.
16. Update the two older documents: the rule at
    `noko-model-list-and-show.md:178`, and the unset `NOKO_MESH_ROOT` case.
17. Run in this order, in the foreground, and report each exit status and log:
    `verify:default-root`, `build:noko`, `verify:providers`,
    `verify:model-list`, `verify:configuration-profiles`,
    `verify:memory-records`, `verify:mesh-local`, `verify:packages`. Then
    `verify:localconfig`, `verify:discovery`, `verify:doctor-storage`,
    `verify:legacy-memory` and `verify:mesh-drone-ops`, whose sources or
    contracts this slice touches.
18. Confirm with `git status --short` that no tracked file was deleted and that
    `vendor/` is unchanged.

## 12. Left open

- `knowledge`, `topic`, `workboard` and `webhost` have their own walkers of
  `.noko/nokoapp`, some with a looser policy for parent directories. Moving
  them changes behaviour and needs its own slice.
- Defaults for `provider serve`, `environment *` and the profile form of
  `config`.
- A lone `--profile NAME` with the default root.
- The operator registry line for `doctor` (`odin/operator/operator.odin:566-571`)
  still shows the pair. It is correct but does not mention the default, and
  `odin/operator/tests/check.py:214` pins the text.
- Import of Rust `providers.json` and other Rust data below the same root. The
  Odin stores neither read nor change it.
- A non-Darwin walker. The pure file is portable, the walk is Darwin only.
- Foreign-owned directories below HOME are tested through the pure decision,
  because creating one needs privileges. Case I covers a foreign-owned HOME.

## 13. Implementation status

Implemented as designed. The source-reading note at the top describes the
design step only.

Passed after implementation: `verify:default-root`, `build:noko`,
`verify:providers`, `verify:model-list`, `verify:configuration-profiles`,
`verify:memory-records`, `verify:mesh-local`, `verify:packages`,
`verify:localconfig`, `verify:discovery`, `verify:doctor-storage`,
`verify:legacy-memory` and `verify:mesh-drone-ops`. `mise run test` was not
run as a whole. Every item of section 12 stays open.

Three repairs outside section 7 were needed because `verify:model-list`,
`verify:providers` or `verify:configuration-profiles` failed on files this
slice had not touched:

- `tests/providers/replay_check.py` and `tests/model_list/replay_check.py`
  link `odin/profilemodels` into the mutant copy, which `odin/modelswitch`
  imports.
- `odin/modelcatalog/proofs/ModelCatalog.lean` uses `Bool.cond_true` and
  `Bool.cond_false`, the current names of the deprecated lemmas.
- `catalog_load` in `odin/localconfig` is package-private instead of
  file-private. It is still not exported, and the compiler now reports the
  refusal the existing public boundary probe expects. This departs from the
  rule in section 7 not to change `odin/localconfig`.

One detail differs from section 5: a directory made by the walk is given mode
0700 with `fchmodat` (not following links) before it is reopened, because a
narrow umask can otherwise make it impossible to open.

The walk reports `IO` with the cause `Release` when HOME, a parent or the
admitted folder does not close cleanly. A child already open is closed too. An
earlier refusal is reported in place of the close error.
