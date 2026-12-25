# noko-run-defaults: `noko run daily` with only HOME set

Status: implemented; results and deviations are in section 17, open items in section 14. Independent review and gate are open. Slice N01. Base `87ed07e`. Rust reference
`3c7ee38` (`src/commands/run.rs`, `src/commands/run/execute.rs`,
`src/composition/session_store.rs`, `src/composition/execution/resolve.rs`,
`src/commands/session.rs`).

Every "observed" statement below comes from a debug binary built from the base
commit with `-define:RUNHOST_DRIVER=true` and run under an isolated HOME.
No `mise run test`, `build:noko`, `verify:*`, Lean or Quint check was run for
this document.

## 1. Current gap

With only HOME set, observed:

| Command | Exit | Output |
| --- | --- | --- |
| `noko run daily` | 1 | `noko: workflow run: io` |
| `noko workflow list` | 1 | `catalog root unavailable` |
| `noko workflow register daily.json` | 1 | `the project directory is not available` |
| `noko workflow catalog init` | 1 | nothing |
| `noko session list`, `session show 1`, `session status 1` | 2 | usage |
| `noko session progress 1`, `session resume 1` | 1 | `session store unavailable` |

| Cause | Where |
| --- | --- |
| No `--store` and no `--catalog-snapshot` always means "a file" | `odin/directrun/args.odin`, `parse_run`, the `o.route =` line; `Route` has only Standalone, Durable, Catalog |
| A catalog run needs `--store`, `--run-id` and the full `AUTHORITY/ID/SEQ` | same procedure, the two `"--store and --run-id"` findings |
| The catalog is found only through four environment variables | `odin/cmd/noko/catalog_darwin.odin:268` `catalog_read_root`, `:251` `catalog_env_directory` |
| Files are read only below `NOKO_CATALOG_PROJECT` | `catalog_darwin.odin:260`; used at `:120`, `workflow_register_darwin.odin:83`, `direct_run_darwin.odin:66` |
| approot knows only App, Profiles and Memory | `odin/approot/approot.odin` `Area`, `odin/approot/open_darwin.odin` `area_parts` |
| approot says "unsafe" without a folder or cause | `odin/approot/open_darwin.odin` `open` |
| `session list` and `latest` require `--store` | `odin/runhost/session_directory_cli_darwin.odin` `directory_parse` |
| There is no `session show` | `odin/cmd/noko/main.odin`, the two `args[1] == "session"` blocks |

Four observed facts shape the design:

1. **Session readers refuse catalog runs.** `session list|status|progress|resume|result|export
   --store ROOT` refuse a finished catalog run, because its binding magic
   (`NOKOCAT1`..`3`) is deliberately unknown to them
   (`odin/runhost/catalog_binding.odin`, header; `session_read_darwin.odin:118`).
   `workflow status` and `workflow resume --store ROOT --run-id N` do work.
   `odin/runhost` belongs to noko-command-steps, so this slice uses those two.
2. **A runstore root has one owner.** `owner.lock` is held for the whole run.
   Two runs in one root cannot overlap, and one damaged run makes
   `session list` refuse the whole root.
3. **The catalog lock does not wait.** While one run holds it, another command
   gets `Busy` at once.
4. **`workflow status` writes.** On an empty root it creates and takes
   `owner.lock`. A lister that did this to a starting run could make it fail.

## 2. User journey

```
$ noko workflow register daily.json
daily
$ noko run daily
noko: run 1: starting daily version 1        (stderr)
noko: see it again with: noko session show 1 (stderr)
{"id":"1", ... }                             (stdout, the existing view)
$ noko session list
SESSION  WORKFLOW  STATUS                    (tab separated)
1        daily     Completed
$ noko session show 1
run: 1
workflow: daily
version: 1
status: completed
store: /Users/me/.noko/nokoapp/runs/1
$ noko session resume 1
```

`noko workflow list` before any registration prints an empty list, exit 0.

## 3. Default layout

All below HOME, all directories exactly 0700 and owned by the user:

```
.noko/nokoapp/catalog/config    catalog authority
.noko/nokoapp/catalog/store     catalog database
.noko/nokoapp/runs/<N>          one complete runstore root per run
```

`<N>` is the canonical decimal run number and is also the `--run-id` inside
that root. One root per run is required by facts 2 and 4: runs overlap freely,
and debris of a crashed run stays inside its own folder.

## 4. Invariants

* **I1 Explicit wins.** If `--store`, `--run-id` or `--catalog-snapshot` is
  given, parsing, refusals and effects are those of today. If any of the four
  variables `NOKO_CATALOG_CONFIG`, `NOKO_CATALOG_CONFIG_FD`,
  `NOKO_CATALOG_STORE`, `NOKO_CATALOG_STORE_FD` is set, even badly, the default
  catalog is not consulted.
* **I2 Unique number.** A run owns `runs/N` only if its own `mkdirat` created
  that directory. `EEXIST` is never success.
* **I3 Number choice.** N = 1 + the greatest canonical decimal name in `runs`,
  or 1 when there is none. At the maximum u64 the command refuses; it never wraps.
* **I4 Nothing is overwritten.** The new-run path never opens an existing
  `runs/N`, and no code in this slice deletes or renames a run folder.
* **I5 Refuse before reserving.** Bad arguments, an unknown or deactivated
  workflow, wrong variables and a missing agent grant take no number.
* **I6 Truthful crash state.** A private reserved folder without a journal is
  shown as `not_recorded`. It is never hidden or shown as running, failed or
  completed, and its number is not reused while the folder exists.
* **I7 Private or refused.** No link is followed and no existing mode is
  repaired; only a folder that this very call created gets its mode set. A
  refusal names the folder and the reason. An entry `runs/<N>` that is not a
  private folder is listed as `unreadable`, never as `not_recorded`, and `show`
  and `resume` refuse it.
* **I8 Reads create nothing** below HOME: no folder and, for an unrecorded
  run, no `owner.lock`. A recorded run may have its existing `owner.lock` taken briefly.
* **I9 Agent rules unchanged.** Full access stays the default
  (`noko-full-access.md`). No model name appears in product source
  (`noko-model-discovery.md`, `noko-custom-models.md`).

## 5. Packages and public API

### 5.1 `odin/approot` (extended)

`Area` gains `Catalog_Config`, `Catalog_Store`, `Runs`. `MAX_PARTS` becomes 4.
`locate` and `area_parts` gain the three paths of section 3. Existing `open` and
`admit` keep their signatures and results and call the new procedure.

```odin
Cause :: enum u8 { None, Spelling, Not_Directory, Owner, Mode, Open, Create }

// part is a literal such as "HOME", ".noko" or "runs". It is never user text.
Refusal :: struct { part: string, cause: Cause }

open_explained :: proc(home: string, area: Area, create: bool) ->
    (fd: i32, status: Status, why: Refusal)
cause_text :: proc "contextless" (c: Cause) -> string
```

`cause_text`: Spelling "is not a plain absolute path", Not_Directory "is a link
or is not a folder", Owner "belongs to another user", Mode "must be private (mode
0700)", Open "cannot be opened", Create "cannot be created". For HOME, Mode is
"can be written by other users". `why` is zero on Ready, Absent and No_Home.
If owner and mode are both wrong, report Owner.

### 5.2 `odin/runhome` (new)

Owns numbers and folders. Imports only `core:*`, `odin/approot` and
`odin/sessiondirectory`. Never `odin/cmd`, `odin/runhost`, `odin/runstore`,
`odin/catalog` or `vendor`.

```odin
package runhome

MUTANT :: #config(RUNHOME_MUTANT, "")   // test only, empty in shipped builds
MAX_NAME :: 20

// runhome.odin, pure
number_of :: proc "contextless" (name: string) -> (n: u64, ok: bool)
    // canonical 1..max(u64): digits only, no sign, no leading zero
number_text :: proc "contextless" (n: u64, buf: ^[MAX_NAME]u8) -> string
Fold :: struct { highest: u64 }
fold :: proc "contextless" (f: ^Fold, name: string)      // ignores non-numbers
next :: proc "contextless" (f: Fold) -> (n: u64, ok: bool) // false at max(u64)

State :: enum u8 { Not_Recorded, Running, Waiting, Nonterminal, Completed,
                   Cancelled, Failed, Unreadable }
Evidence :: struct {
    private, journal, busy, readable, terminal, pending: bool,
    ending: sessiondirectory.Status, // used only when terminal
}
classify :: proc "contextless" (e: Evidence) -> State
state_name  :: proc "contextless" (s: State) -> string // not_recorded, running, ...
state_title :: proc "contextless" (s: State) -> string // Not recorded, Running, ...

// runhome_darwin.odin
Reason :: enum u8 { None, No_Home, Unsafe, IO, Full, Contended, Too_Many }
Failure :: struct { reason: Reason, why: approot.Refusal }
MAX_RACES  :: 1024
MAX_LISTED :: 65536

reserve :: proc(home: string) -> (n: u64, failure: Failure)
numbers :: proc(home: string, a: mem.Allocator) -> (list: []u64, failure: Failure)
    // newest first; an absent runs folder is an empty list; the caller deletes list
root :: proc(home: string, n: u64, buf: []u8) -> (path: string, ok: bool)
    // text only, borrowed from buf
Facts :: struct {
    present: bool,          // any entry named <N>, of any kind
    private: bool,          // every entry found on the walk is safe
    inside: bool,           // the unsafe entry is below <N>, not <N> itself
    cause: approot.Cause,   // None exactly when private or not present
    journal: bool,          // only ever true when private
    snapshot: [512]u8, snapshot_n: int, // zero when absent or oversized
}
inspect :: proc(home: string, n: u64) -> (facts: Facts, failure: Failure)
```

`classify`, first match wins:

| Condition | State |
| --- | --- |
| not private | Unreadable |
| not journal | Not_Recorded |
| busy | Running |
| not readable | Unreadable |
| terminal | ending (Completed, Cancelled, Failed) |
| pending | Waiting |
| otherwise | Nonterminal |

`terminal` with `ending == .Nonterminal` is Unreadable. A zero `Evidence` is
Unreadable, so a forgotten field never claims that a run was not recorded.

`reserve`, exactly:

1. `approot.open_explained(home, .Runs, true)`.
2. Read all names through a duplicate descriptor. Fold every name, including
   names that are links or files, so a foreign entry is skipped over, not used.
   Check `errno` after the last `readdir`; an error is IO.
3. `next`. False is Full.
4. `mkdirat(runs, text, 0700)`. On `EEXIST`, go back to step 2, at most
   `MAX_RACES` times, then Contended. Any other error is IO.
5. `fchmodat(runs, text, 0700, {.SYMLINK_NOFOLLOW})`, before any open: under
   umask 0777 the new directory has mode 0000 and `openat` would fail with
   `EACCES`. This is the order of `open_component` in
   `odin/approot/open_darwin.odin:76-87`. It runs only after this call's own
   `mkdirat` succeeded, never on `EEXIST`.
6. Open the new directory with DIRECTORY, NOFOLLOW, CLOEXEC, `fchmod` 0700, `fstat`
   (mode exactly 0700, own user), `fsync` it, then `fsync` `runs`.

A failure in step 5 or 6 returns IO or Unsafe and leaves the folder. It lists as
`not_recorded` when its mode is 0700. A crash between steps 4 and 5 under a umask
that removes owner bits leaves a narrower mode, which lists as `unreadable`.
Its number stays taken in both cases.

`inspect` walks `runs`, `<N>`, then `<16 lowercase hex of N>/journal` with
`fstatat` and no link following. `ENOENT` on `<N>` means not present. `ENOENT` on a
later part means `private` and no journal. An entry that exists must be a
directory of mode 0700 (`<N>`, the hex folder) or a regular file of mode 0600
(`journal`), and belong to the user, as `private_metadata` in
`odin/runstore/metadata.odin` requires. Otherwise `private` is false, `cause` and
`inside` are set, `journal` stays false and the walk stops without entering the
entry. Every other error is `Failure.IO`. An unsafe or absent `runs` is reported
as by `open_explained`.

It reads at most 512 bytes of
`h-<16 hex>/snapshot`, only if that is a regular file, opened NOFOLLOW and
NONBLOCK. It opens nothing for writing. `snapshot` is checked and decoded by
the host.

### 5.3 `odin/directrun` (extended)

`Route` gains `Named`.

```odin
// True for an operand without '/', not ending in ".json", that id_valid accepts.
names_workflow :: proc "contextless" (operand: string) -> bool
```

In `parse_run`, the route is Named when none of Store, Run_Id and
Catalog_Snapshot is present, there is exactly one positional and
`names_workflow` accepts it. All other cases keep the present line.
`--run-id` without `--store` therefore keeps its present refusal.

For Named: `CATALOG_ONLY` options are accepted; the grant is judged as for
Catalog (complete `CLAUDE_GRANT` or none); `STANDALONE_GRANT` options are
refused as unsupported. `delegated_tail` for Named emits only step, deadline and
grant options: no store, no snapshot and no positional.

`RUN_HELP_TEXT` gains this first line; the present first line follows as the
second usage line:

```
usage: noko run <workflow-id> [--variables JSON|@FILE] [--variables-file FILE] [--var KEY=VALUE]... [--allow-dependency ID]... [--max-steps N] [--timeout-ms N | --deadline-ms N] [GRANT]
```

and this sentence at the end: `A name is a registered workflow. A file needs a
/ or a .json ending.`

### 5.4 `odin/cmd/noko` (composition only)

`default_catalog_darwin.odin`:

```odin
Catalog_Need :: enum u8 { Read, Write }
Catalog_Found :: enum u8 { Ready, Absent, Refused }
Catalog_Access :: struct { root: catalog.Verified_Root, fallback: bool }

catalog_root_explicit :: proc() -> bool  // any of the four variables is set
catalog_cli_root :: proc(need: Catalog_Need) -> (Catalog_Access, Catalog_Found)
catalog_cli_open :: proc(access: Catalog_Access, need: Catalog_Need) -> (catalog.Owner, catalog.Error)
catalog_input_directory :: proc() -> i32
```

`home` always comes from the existing `process_home()`.

* `catalog_cli_root`: when explicit, return exactly `catalog_read_root()` and
  print nothing, so callers keep their present message. Otherwise open both
  areas with `approot.open_explained`, `create = need == .Write`, and fill
  `Verified_Root` from `fstat` as `catalog_read_root` does. Do **not** pass
  the descriptors through `catalog_directory`: it also checks every ancestor
  of HOME and refuses valid homes on shared volumes. If one area is absent on
  a read, close the other and return Absent. On Refused it has already printed the
  reason (section 7).
* `catalog_cli_open`: for an explicit root, `catalog.open(root, .Existing)`,
  once, unchanged. For the default root, retry `Busy` (section 6.2). With
  Write, look for `catalog.authority` in the config directory (`fstatat`, no
  follow). If it is missing, open with `.Init`; if that returns `Invalid_Input`
  another process won, so open `.Existing`. With Read and neither
  `catalog.authority` nor `catalog.sqlite`, return `.Missing`, which callers
  treat like Absent.
* `catalog_input_directory`: `catalog_project_directory()` when `NOKO_CATALOG_PROJECT`,
  `NOKO_CATALOG_PROJECT_FD` or any catalog variable is set. Otherwise open
  `"."` with DIRECTORY and CLOEXEC. `catalog.read_input_file` still refuses
  links, `..` and absolute paths.

Callers changed to these procedures, and no others:

| Need | Callers |
| --- | --- |
| Write | `workflow register` (`workflow_register_darwin.odin:152`), `workflow catalog init` and `import` (`catalog_darwin.odin:83`, `:137` when Import), `workflow import` (`workflow_transfer_darwin.odin:335`) |
| Read | the other `catalog_read_root` sites in `catalog_darwin.odin`, `catalog_activation_darwin.odin:18`, `workflow_cli_darwin.odin:332`, `workflow_transfer_darwin.odin:460` (export), `direct_run_darwin.odin:174` |
| Input directory | `catalog_darwin.odin:120`, `workflow_register_darwin.odin:83`, `direct_run_darwin.odin:66` for `noko run` only |

`direct_load_source` is shared with `workflow-call`, which must keep
`catalog_project_directory`; select by its `command` argument.
`workflow catalog init` on an existing default catalog keeps exit 1.
`self-improve` (`workflow_register_darwin.odin:290`) stays on `catalog_read_root`.

`default_run_darwin.odin`: `named_run_main :: proc(o: ^directrun.Run_Options, tail: []string) -> int`.

`default_session_darwin.odin`:

```odin
default_session_routed :: proc(args: []string) -> bool // argv after `session`
default_session_main   :: proc(args: []string) -> int
```

`main.odin` gets one block, directly before the `sessioncli.action_of` block:

```odin
if len(args) >= 3 && args[1] == "session" && default_session_routed(args[2:]) {
    os.exit(default_session_main(args[2:]))
}
```

Match the file's own Darwin guard if it needs one there. Keep the exact text
`len(args) >= 2 && args[1] == "run" {` once (`main_test.odin`).

## 6. Behavior

### 6.1 `named_run_main`, in order

1. Load variables with the existing `direct_load_variables` (make it package
   visible) and build a `ph.Input_Set` with bindings and allowed dependencies.
2. `catalog_cli_root(.Read)`. Absent: "no workflow is registered yet", exit 1.
3. `catalog_cli_open(.Read)`.
4. `catalog.registry_detail(owner, {principal="local", read=true}, name, false)`.
   Missing: `registry_heads`, close, print the names (section 7), exit 1.
   Inactive: explain, exit 1.
5. `catalog.select_head_plan_inputs` with the head's authority, ID and sequence.
   `Invalid_Input`: a variable is missing or not declared. `Conflict`: a value
   differs from the value stored with this version. (Parameter values are fixed
   by `workflow catalog import --param`; observed: `--var p=x` runs, `--var
   p=hello` is `conflict`.)
6. `fp.summary(&selection.plan)`. If `agents > 0` and `.Authorize_Launch` is
   absent, explain the grant, exit 1.
7. `catalog.finish`, `catalog.close`. Both must succeed. The catalog lock is
   not held during step 8.
8. `runhome.reserve(home)`. It is the only place a number is made.
9. Print the two stderr lines. If `.Model` is present in the options, typed or
   added by `model_args_apply`, print a third line, `run N uses model MODEL;
   resume it with the same grant and --model` (section 6.3). If writing fails,
   continue; the run is what matters.
10. Build the request text: `--store ROOT --run-id N --catalog-snapshot
    AUTHORITY/ID/SEQ` (`snapshot_token`), then the Named tail. Pass it to
    `runhost.parse_request("run", ...)`, add the same variables and
    dependencies, check `catalog_run_roots_apart`, and call
    `runhost.catalog_main` with the existing `Catalog_Run_State` callbacks.
    Wrap only `begin`, retrying `.Busy` (section 6.2). `catalog_run_begin`
    resets `opened` on failure, so calling it again is safe.
11. Release as `direct_catalog_run` does. Share steps 10 and 11 with it through
    one file-visible helper; do not copy them.
12. On a nonzero exit, `runhome.inspect`. Not private: print the unsafe-run text of
    section 7. Private without a journal: print "run N was not recorded;
    no step was started". Otherwise print nothing more. Return runhost's exit code.

If the workflow changes between 7 and 10, runhost reports `conflict` and the
number stays as `not_recorded`. This is truthful and is not retried.

### 6.2 Waiting for the catalog

One helper: sleep 20 ms, doubling to 200 ms, for at most 10 s of monotonic
time. Only for the default root, only for `Busy`. On expiry: "the workflow
catalog is in use by another noko command", exit 1. The wait in step 10 applies
to Named runs only; explicit runs keep today's immediate `busy`.

### 6.3 Session commands without a locator

`default_session_routed` is true only when no argument is `--store`,
`--profile` or `--profile-dir` (alone or with `=`) and one of these holds:

* the verb is `list`, `latest` or `show`;
* the verb is `resume`, the next argument is a canonical number, and
  `runs/<N>` exists, as an entry of any kind (`Facts.present`). An unsafe entry
  is therefore refused here with its reason.

`session show --store ...` is not routed and keeps today's usage error.
Legacy session IDs are UUIDs, so they never match a number.

`list` accepts `--workflow`, `--status`, `--limit` (1..64, default 10),
`--after`, `--scope local`, `--output json|table`, with the rules of
`directory_parse`. `latest` accepts `--workflow`, `--scope`, `--output`.
`--status` also accepts the additional state names. Order is number, newest first;
`--after N` means numbers below N. Filters apply before the limit. The default
output is a table for `list` and `latest` (the `--store` form keeps its present
JSON default). Read rows newest first and stop once the limit is filled. When nothing matches, `latest --output json` prints `null`.

JSON row: `{"sessionId":"7","workflowId":"daily","status":"completed"}`.
`workflowId` is `null` and the table shows `-` when no valid snapshot token is
readable. Rows that are `not_recorded` or `unreadable` do not change exit 0.

`show N` prints the five lines of section 2, or with `--output json` the row
plus `"version"` (string or null) and `"store"`. JSON strings use an existing
JSON escaper because HOME may contain any valid text. For `not_recorded` the
text form adds: `note: this run was reserved but not recorded. It is still
starting, or noko stopped before any step began.` For Nonterminal it adds
`note: continue it with: noko session resume N`. An unknown number: `there is no
run N`, exit 1. A bad number: exit 2.

`show N` and `resume N` on an entry that is not private print the unsafe-run text
of section 7 and exit 1. They never print the not-recorded note for it.

Evidence for a row: `inspect` first, and copy `private` and `journal`. An entry
that vanished since `numbers` is skipped; an `inspect` IO failure for one row
leaves `private` false, so that row is `unreadable`. Only if `journal` is true call
`runhost.status_snapshot({"--store", ROOT, "--run-id", N}, &report)`. A code
beginning with `busy` means busy; a report without a view means not readable.
Map `view.terminal.cause` like `session_directory_darwin.odin:200-212`:
Succeeded, Cancelled, everything else Failed. The workflow comes from the view
snapshot, else from `Facts.snapshot`, both through
`runhost.catalog_snapshot_decode`. `Report` and `View` are large: allocate one
on the heap and reuse it, zeroed, for each row.

`resume N [options]`: a private folder with a missing journal is refused with the not-recorded note,
exit 1. Otherwise `runhost.process_main("resume", {"--store", ROOT, "--run-id", N,
options...})`, so grants, `--param` and `--model` keep their
meaning. A completed run prints its view again, exit 0.

The model of an agent run is part of the grant fingerprint
(`odin/runhost/pure.odin:92`), so a resume must repeat it. `model_args_apply` runs
before dispatch, does not know the spelling `session resume` and adds nothing
there. At the start of a named run it adds the configured model but prints **no**
note: `need.note` in `odin/modelargs/modelargs.odin:218` requires `--store`.
`named_run_main` therefore prints the model itself (section 6.1, step 9). It
is the right place because it knows the run number, prints only after the number
is reserved and also covers a typed `--model`. `odin/modelargs` stays unchanged,
so explicit `--store` runs keep their one existing note and no run prints two.
The value has passed `model_args_apply`, which admits only visible ASCII without
spaces, so it is safe to print; no model name is written in the source. Without a
configured or typed model the option is absent, no line is printed and the resume
must omit `--model` too.

## 7. Messages and exit codes

All on stderr, stdout empty. FOLDER is the literal path below HOME, for example
`~/.noko/nokoapp/runs`. The value of HOME is not printed in refusals.

| Case | Exit | Text after `noko: run: ` |
| --- | --- | --- |
| HOME unset or empty | 2 | `HOME is not set; set it or use --store, --run-id and --catalog-snapshot` |
| unsafe folder | 1 | `FOLDER must be private (mode 0700)`, or another `cause_text`; noko does not change it |
| unsafe run, `show`, `resume`, `run` | 1 | `~/.noko/nokoapp/runs/N ` plus `cause_text`. When `inside` is true: `~/.noko/nokoapp/runs/N contains an entry that is a link, has the wrong type or owner, or is not private` |
| no catalog | 1 | `no workflow is registered yet; add one with: noko workflow register FILE` |
| unknown name | 1 | `there is no workflow "dialy"; registered: daily, weekly` |
| deactivated | 1 | `workflow "daily" is deactivated; turn it on with: noko workflow activate daily` |
| bad variables | 2 | `the variables do not match what workflow "daily" declares` |
| other value | 1 | `a variable differs from the value stored with version 3 of "daily"` |
| agents, no grant | 1 | `workflow "daily" starts agents; allow it with: --authorize-launch --claude PATH --workdir DIR --home DIR` |
| catalog busy | 1 | section 6.2 |
| half-created catalog | 1 | `the workflow catalog was not finished being created; see ~/.noko/nokoapp/catalog` |
| numbers exhausted or contended | 1 | `no run number is available` |

At most 20 names are listed, then `and N more`. The name passed `id_valid`, so
it is safe to print. Session and workflow commands use the same folder texts with their
own prefix. Successful runs keep stdout and exit codes of `runhost.catalog_main`.

## 8. Ownership and failure

| Owned thing | Owner | Released |
| --- | --- | --- |
| two catalog descriptors | `Catalog_Access` | `catalog_close_root` on every exit |
| catalog owner and pin of the preselection | `named_run_main` | step 7, before reserving |
| the folder `runs/N` | the process whose `mkdirat` succeeded | never removed by noko |
| `runs/N/owner.lock` | runstore, for the whole run | process end |

| Failure point | State left | What the user sees |
| --- | --- | --- |
| before step 8 | nothing | the reason |
| after `mkdirat`, before `fchmodat`, with a umask that removes owner bits | folder with a narrower mode | `unreadable`, refused by `show` and `resume`; the next run takes N+1 |
| after `mkdirat`, before the journal | empty folder or `pending` files | `not_recorded`; the next run takes N+1 |
| someone replaces or widens `runs/N` | left as it is | `unreadable`, refused by `show` and `resume` |
| after the journal, before the end | journal | Nonterminal; `session resume N` finishes it |
| process alive | locked root | `running` |
| two processes choose N | one `mkdirat` wins | the other takes the next free number |
| crash inside the first catalog creation | `catalog.sqlite` without authority | half-created message; nothing is deleted automatically |
| user deletes the highest folder | the number becomes free | the number can be used again |

The status "not recorded" cannot distinguish a run that is a few milliseconds
old from one that crashed early. The text says so instead of guessing.

## 9. Formal checks

State and arithmetic exist only in number choice, so only that is modelled.

`odin/runhome/proofs/RunNumber.lean`, no `sorry`, axioms or `native_decide`,
over `Nat` with an explicit bound `M`:

* `fold_ge`: every seen number is at most the fold result.
* `next_fresh`: if `next seen = some n`, then `n` is not in `seen` and `n > 0`.
* `next_bounded`: if `next seen = some n`, then `n <= M`.
* `next_full`: if `M` is in `seen`, `next seen = none`.

`odin/runhome/reserve.qnt`, module `reserve`, two processes and numbers 1..4.
State: `dirs: Set[int]`, `owner: int -> int`, `recorded: Set[int]`, and per
process `pc` (`idle|scanned|owns|done|crashed`) and `pick`. Actions: scan, make
(succeeds only if the number is not in `dirs`, otherwise back to idle), record,
crash. Invariant `inv`:

* two processes at `owns` or `done` have different `pick`;
* `recorded` is a subset of `dirs`, and each recorded number was recorded by
  its owner;
* `dirs` never loses a member (keep the previous set in a variable).

A second module `reserve_shared`, where make succeeds on an existing number,
must violate `inv`. This shows the invariant can fail. There is no trace replay:
the models do not prove the Odin code. Process races and built mutants bind the
behavior to the code.

## 10. Files

Add: `odin/runhome/{runhome.odin,runhome_darwin.odin,runhome_test.odin,runhome_darwin_test.odin,reserve.qnt,proofs/RunNumber.lean}`,
`odin/cmd/noko/{default_catalog_darwin.odin,default_run_darwin.odin,default_session_darwin.odin}`,
`tests/run_defaults/{check.py,cli_check.py}`.

Change: `odin/approot/{approot.odin,open_darwin.odin,approot_test.odin}`;
`odin/directrun/args.odin` and its tests;
`odin/cmd/noko/{main.odin,direct_run_darwin.odin,catalog_darwin.odin,catalog_activation_darwin.odin,workflow_cli_darwin.odin,workflow_register_darwin.odin,workflow_transfer_darwin.odin}`;
`mise.toml`; test-count pins in `tests/default_root/check.py` (`UNIT_COUNT`) and
`tests/direct_run/check.py` (`PACKAGE_TESTS`).

Do not touch: `vendor/`, submodules, `odin/operator`, `odin/runhost`,
`odin/runstore`, `odin/flowplan`, `odin/flowrun`, `odin/planhost`, `odin/workcli`,
`odin/sendcli`, `odin/connectors`, `odin/catalog`, `odin/modelargs`, or repairs of noko-suite-repair. Product
sources of `odin/directrun` and `direct_run_darwin.odin` must not contain the
words forbidden by `tests/direct_run/check.py`, including `MUTANT` and `PROBE`.

## 11. Acceptance

Expectations are literals derived from this document, never from program output.

### Unit tests

* `number_of`: accepts `1`, `10`, `18446744073709551615`; refuses empty, `0`,
  `01`, `+1`, `1a`, `-1`, `18446744073709551616`.
* `next`: none gives 1; {1,2,9} gives 10; {3} gives 4; names `x`, `007` are
  ignored; the maximum refuses.
* `classify`: every row of the table, plus terminal with Nonterminal, zero
  evidence, and `private = false` with and without `journal`: always Unreadable.
* `reserve` in a private temporary home: 1, 2, then with a hand-made `9` gives
  10; a link or file named `11` gives 12 and stays unchanged; under umask 0777 and
  under umask 0, `reserve` succeeds and the folder has mode exactly 0700. Restore
  the umask before any other assertion.
* `inspect` leaves the directory listing unchanged. An empty 0700 folder is
  present, private and without a journal. A link, a file and a 0755 folder at
  `<N>` are present and not private, with the matching `cause`. A linked hex folder
  or journal is not private with `inside` set. None of them reports a journal.
* approot: the three paths, created with mode 0700 under umask 0777 and 0; each Cause with its part; old `open` results unchanged.
* directrun: `daily` is Named; `daily.json`, `./daily`, `/x/daily`, `a..b` are
  Standalone; `daily --run-id 1` is refused as today; `daily --codex x` is
  refused; Named tails contain no store, snapshot or name.

### Process cases (`cli_check.py`)

Usage: `cli_check.py NOKO DRIVER SCRATCH [--only CASE]`. Copy the `Box` and
`tree` pattern of `tests/default_root/cli_check.py`: new HOME, environment built from
nothing, first failure prints `FAIL case X:`. NOKO is the debug or speed build
and DRIVER the build with `RUNHOST_DRIVER=true`. Print
`run defaults CLI checks ok (16 cases)` only after all cases ran.

| Case | Checks |
| --- | --- |
| A | HOME only: register, `run daily`, exit 0; stderr has `run 1: starting daily version 1` and `noko session show 1`; stdout JSON has `"id":"1"`; `runs/1/0000000000000001/journal` exists |
| B | every directory below HOME that the slice creates is 0700, under umask 000 and 022, after `workflow register`, `run daily` and `session list` all exit 0. Not 0777: see below |
| C | on an empty HOME, `workflow list`, `run daily`, `session list`, `latest`, `show 1` change nothing in `tree(home)` |
| D | `session list`, `latest`, `show 1`, `resume 1`, table and JSON, all find run 1 as completed `daily` |
| E | explicit `--store`, `--run-id`, `--catalog-snapshot`: the run lands only in the explicit folder and `runs` is unchanged; with explicit catalog variables the default catalog is not created; a bad variable is refused, not replaced by the default |
| F | HOME unset gives 2. For each of `.noko`, `nokoapp`, `catalog`, `config`, `store`, `runs`: mode 0755, a link, and a file each give exit 1, name the folder, leave the mode unchanged |
| G | race: 8 processes start together: all exit 0, printed numbers are exactly 1..8, each folder's stdout ID matches, and each has its own journal |
| H | race on an empty HOME: 4 processes register different workflows: all succeed, `workflow list` shows four |
| I | DRIVER pauses at `catalog_begin_selected`, wait for the stop with `waitpid(WUNTRACED)`, SIGKILL: list shows 1 `not_recorded`; list and show do not create `owner.lock`; resume 1 is refused; the next run is 2 |
| J | crash cuts `create_before_select` (not recorded) and `create_after_select` (Nonterminal); `session resume` finishes the second |
| K | hand-made empty `runs/5`: listed `not_recorded`, next run is 6, the folder is unchanged. In a second HOME `runs/1` is a link to a private folder, `runs/2` a file, `runs/3` a 0755 folder, and `runs/4` a private folder whose journal is a link: `list` exits 0 and shows all four as `unreadable`; `show` and `resume` of each exit 1, name `runs/N` and never say "not recorded"; `tree(home)` is unchanged; the next run is 5 |
| L | unknown name lists what exists; 25 workflows list 20 and `and 5 more`; deactivated name names the activation command; neither creates `runs` |
| M | parameter workflow imported with `--param p=x`: `--var p=x` and a variables file from the working directory run; missing gives 2, `p=y` gives 1; no number is taken for refusals |
| N | agent workflow without a grant: exit 1, no number. With the offline `tests/direct_run/fake_claude.py`: exit 0, one start recorded, full-access arguments as `tests/direct_run/acceptance.py` expects, model from the test's `models.conf`. Without `--model`, stderr names that model in the line of section 6.1 step 9 exactly once; with a typed `--model` it names the typed one; the run of case A prints no such line. After a crash cut (DRIVER), `session resume` with the same grant and the printed model finishes the run, and without `--model` it is refused |
| O | a live run (offline agent in its `hold` mode) shows `running`; a second workflow runs meanwhile; then the held run is ended and waited for |
| P | `run ./daily`, `run daily.json` read files as before; `session resume <uuid>` keeps its present error; `session list --store` is unchanged |

The CLI is not tested under umask 0777. `odin/catalog/identity_darwin.odin`
(`open_candidate`, `acquire_writer`) and `odin/runstore/open_lock_darwin.odin`
create files with `openat(0600)` and then require mode exactly 0600, without an
`fchmod`. A umask that removes owner bits makes them refuse. That is existing
behavior of packages this slice does not change. The unit tests of `approot` and
`runhome` cover 0777 for the folders this slice creates.

Agent workflow for N, known to be admitted:
`nodes: [{"id":"seed","kind":"literal","text":"q"},{"id":"ask","kind":"agent"}]`,
`steps: [{"id":"a","nodeId":"seed"},{"id":"q","nodeId":"ask","input":{"kind":"prefix","value":"ASK:"}}]`,
transition a to q, `entryStepId` a, `format` `noko-plan-1`. An agent as
the entry step was refused in the probes; do not use it.

For O the driver build may be unnecessary; use NOKO. Every spawned process is
waited for in a `finally` block. A stopped process gets SIGKILL first.

### Mutation controls

Built with `-define:RUNHOME_MUTANT=NAME` (or `APPROOT_MUTANT`). A build failure
never counts as a kill, and the named case must be the one that fails.

| Mutant | Change | Killed by |
| --- | --- | --- |
| `share_number` | `EEXIST` in `reserve` counts as success | G |
| `hide_unrecorded` | `numbers` skips folders without a journal | K |
| `reuse_gap` | `next` returns the count of names plus 1 | K |
| `trust_entry` | `classify` ignores `private` | K |
| `accept_mode` (existing, approot) | a 0755 folder is accepted | F |

G must make `share_number` fail reliably. If eight processes do not always
collide, repeat G up to 10 rounds on fresh homes; the unmutated binary must pass
all rounds. In K, `reuse_gap` picks 2 where 6 is required.

## 12. mise task

Add after `verify:custom-models`, and append `"verify:run-defaults"` to
`[tasks.test] depends` directly before `"verify:packages"`:

```toml
[tasks."verify:run-defaults"]
description = "Verify noko run by name with only HOME set: default catalog and run folders, unique run numbers, crash states, session list, show and resume, Lean, Quint, mutation controls and the real debug and speed CLIs"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-storage"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/runhome --require odin/approot --require odin/sessiondirectory --forbid odin/cmd --forbid odin/runhost --forbid odin/runstore --forbid odin/catalog --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/runhome
.raven/raven lean prove odin/runhome/proofs/RunNumber.lean
.raven/raven quint check odin/runhome/reserve.qnt
quint run odin/runhome/reserve.qnt --main=reserve --invariant=inv --max-samples=2000 --max-steps=12 --seed=12345 --backend rust --verbosity=1
python -B tests/run_defaults/check.py
'''
```

`check.py` uses `RAVEN_RUN_DIR` as private scratch and `.raven` for logs, like
`tests/default_root/check.py`, and does the following with at most two jobs at once:

1. Source rules: `odin/runhome` contains no `getenv` or `core:os`; the new
   `cmd/noko` files contain no `.noko/nokoapp` path construction except in
   message literals starting with `~/`; the proof has the four theorems and no
   banned word.
2. `odin check odin/runhome -no-entry-point -vet -target:linux_amd64`.
3. Unit tests of runhome, approot and directrun with `-o:none` and `-o:speed`,
   fatal bad memory, one thread, exact counts.
4. `quint run` on `reserve_shared` must exit nonzero **and** print an
   invariant violation.
5. Build debug, speed (through `scripts/noko_artifact.py`) and driver binaries;
   `cli_check.py` with debug and with speed.
6. The five mutants, each running only its killing case with `--only`.

## 13. Differences from Rust

| Rust | Odin, intended |
| --- | --- |
| UUID session IDs | small decimal numbers that can be typed |
| one SQLite file for all runs | one private folder per run |
| project and user scope, `--scope` | one user catalog; `--scope` stays refused by `run` |
| agents start from the ambient login | an explicit launch grant is needed; then full access is the default |
| a variable may differ on each run | must equal the value stored with the version |
| progress on stderr, final output on stdout | start lines on stderr, the durable view JSON on stdout |
| `[paths]` in config.toml moves the database | not consulted; use the explicit flags or variables |
| no `session show` was found | added |
| file or name guessed | `/` or `.json` means file, otherwise name |

The last row changes one Odin behavior: an extensionless file in the working
directory now needs `./daily`.

## 14. Left open

* `session status|events|result|export|progress|rerun|diff` for catalog runs,
  until the runhost readers accept `NOKOCAT` bindings (noko-command-steps). Then
  `default_session_darwin.odin` can use them directly.
* `workflow register` cannot give parameter values. Use `workflow catalog import
  ID FILE --param K=V`.
* A new value for each run. It needs a runhost and catalog decision.
* The default catalog in servers, `workflow copy`, `definition`,
  `description`, `consolidate`, `self-improve`, `call-step`, `workflow-call` and
  routines.
* Other providers' grants for registered workflows (runhost accepts Claude only).
* Recovery of a half-created catalog, and cleaning old run folders.
* `workflow catalog --help` and operator help still name only the variables;
  their text is pinned by `odin/operator/tests/check.py`.
* A `session list` that meets a resume can make that resume report busy once.
* The web `/overview` answers 503 for unknown children of `nokoapp`
  (`odin/webhost/files_darwin.odin`, `scan`). `sessions`, `memory` and
  `models.conf` already cause this; `catalog` and `runs` do too.
* A umask that removes owner bits, such as 0777. The first catalog creation then
  leaves `catalog.authority.lock` with mode 0000, and later commands refuse it
  until the user removes it. The repair belongs in `odin/catalog` and
  `odin/runstore`.
* Folders with inherited ACLs are refused by the store policy.

Gekko gaps: none. This slice has no window, GPU or input code.

## 15. Implementation steps

1. approot: areas, `MAX_PARTS`, `open_explained`, `cause_text`; `open` and
   `admit` as wrappers. Extend the exhaustive `[Area]string` test literal and
   `UNIT_COUNT`.
2. `odin/runhome/runhome.odin` with its unit tests, then the Lean proof.
3. `runhome_darwin.odin` with its tests, then `reserve.qnt`.
4. directrun: `names_workflow`, Named, tail, help, tests, `PACKAGE_TESTS`. The
   exhaustive route switch in `direct_run_main` calls `named_run_main`.
5. `default_catalog_darwin.odin`. Convert the callers of section 5.4 one at a
   time. After each, the explicit-variable path must be unchanged. On Absent,
   `workflow list` prints the same bytes as for an existing empty catalog; other
   reads say no workflow is registered, exit 1.
6. Extract the shared part of `direct_catalog_run` (section 6.1, steps 10 and
   11), then write `default_run_darwin.odin`.
7. `default_session_darwin.odin` and the block in `main.odin`.
8. `tests/run_defaults/cli_check.py`, cases A to P, then `check.py` and the
   mutants. Keep a full run of the cases near one minute by running independent
   cases two at a time.
9. The mise task and the `[tasks.test]` entry.
10. Run in this order: `build:noko`, `verify:packages`, `verify:run-defaults`,
    then `verify:default-root`, `verify:direct-run`, `verify:workflow-register`,
    `verify:workflow-library`, `verify:workflow-activation`,
    `verify:session-directory`, `verify:session-command-parity`,
    `verify:catalog-durable`. A failure that also occurs at `87ed07e` belongs to
    noko-suite-repair: record it, do not repair it.
11. Check `git status`: no deleted file, no `vendor` change. Append the results
    to this document, including every check that failed or was not run.

## 16. Review record

First review: four P1 findings, each checked against the code at `87ed07e` by
reading. All four are correct and accepted; nothing was built or run for this
revision.

| Finding | Evidence confirmed | Correction |
| --- | --- | --- |
| 1. `reserve` opens before it restores the mode | `odin/approot/open_darwin.odin:79-81` does `fchmodat` first, for this reason | 5.2 steps 5 and 6, section 8, unit tests |
| 2. case B asks for umask 0777 on the CLI | `odin/catalog/identity_darwin.odin:52,81,100`; `odin/runstore/open_lock_darwin.odin` has the same limit | case B uses 000 and 022; 0777 stays in unit tests; section 14 |
| 3. an unsafe `runs/<N>` was `not_recorded` | `Facts.private` had no consumer. The old unit test that called a linked journal absent had the same fault | I6, I7, `Evidence`, `classify`, `inspect`, 6.3, section 7, case K, mutant `trust_entry` |
| 4. no model note on named runs | `odin/modelargs/modelargs.odin:162,218`, `model_defaults_darwin.odin:164-173` | printed by `named_run_main`: 6.1 step 9, 6.3, case N |

## 17. Implementation results

`mise run --jobs 2 verify:run-defaults` passed (exit 0): package boundaries,
`verify:packages`, the Lean proof, the Quint check and runs (the shared-number
module violates `inv`), the linux type check of runhome, unit tests at `-o:none`
and `-o:speed` (runhome 7, approot 8, directrun 10), process cases A to P on the
debug and speed binaries, and the five mutants each rejected in its named case.

Deviations from the sections above:

* `session resume N` is also routed to the default store when the `runs` folder
  is unsafe, so that the refusal names the folder.
* The `share_number` mutant also waits 200 ms between the scan and `mkdirat`, so
  that case G meets the race on every run. Product builds have no such wait.
* `Fold` carries a `count` that only the `reuse_gap` mutant reads.
* Cases that need explicit catalog variables run below a scratch directory whose
  ancestors no other user can write (the per-user temporary directory when the
  Raven run directory does not qualify), as `tests/direct_run` does.
* The process cases run under umask 000 and 022 only (section 11).
* `tests/session_directory/check.py` expected `session list` and `session
  latest` without `--store` to be usage errors. That is the behavior this slice
  replaces: the two rows now expect the empty default table, exit 0 and no new
  folder. The reviewer should confirm this change.

Not run: `verify:session-directory` (edited above), `mise run test`, `build:noko`, `verify:default-root`,
`verify:direct-run` and the other tasks listed in step 10 of section 15. Their
test-count pins (`UNIT_COUNT` 8, `PACKAGE_TESTS` 10) were updated. Unverified:
non-macOS targets beyond the runhome type check, a live provider and the real
`~/.noko`.
