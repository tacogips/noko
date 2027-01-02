# noko-app-instances: instances, settings and workers in the Noko app

Design for slice `noko-app-instances` (audit item N52), base commit `b0366a8`.
Rust reference: `3c7ee38`, read with `git show`. It builds on
[noko-app-shell.md](noko-app-shell.md); its rules for screens apply here.

Status: implemented and type checked (`odin check -vet`). Nothing is built,
tested, proved or run. Every check in section 10 is **NOT RUN**, so none of the
behaviour below is verified yet.

## 1. Outcome

`noko-app` gets two more screens.

* **Instances** lists the named workflow instances of the active profile, shows
  what one is made of and its latest runs, removes one, and stops its run.
* **Settings** shows the profiles and the settings of the active one, switches
  and removes profiles, sets the web console's colors, and shows and controls the
  workers of the running `noko serve`.

Workers are a part of Settings and not a third screen: the shell has nine places
(`appshell.MAX_SCREENS`), and N51, N53, N54 and N60 need the others.

### User journey

1. The person opens **Instances**. The header says "Profile default". The list
   has one row per instance: name, workflow, scope and revision.
2. They select `nightly`. Within about a second the panel below shows its
   workflow, the names of its environment variables and node settings, never a
   value, and its five newest runs.
3. Run 12 is running. **Stop run** asks "Stop run 12 of nightly?" with
   **Yes, stop** and **Keep**. The bar then says "Stop requested. Run 12 ends
   after its current work." The row changes when the run has settled.
4. **Remove** asks "Remove user instance nightly?". If somebody changed the instance
   in the meantime nothing is removed and the bar says so.
5. In **Settings** they select the profile `work` and press **Use this
   profile**. Instances then shows the instances of `work`.
6. With `NOKO_WORKERS_PROFILE=default NOKO_WORKERS_WRITE_PROFILE=default noko
   serve` running, they choose 3 workers, **Enable** and **Start**. The line goes
   from "Starting: 0 of 3 ready" to "Running: 3 of 3 ready. Self-check result 6."
7. Without `noko serve` the line says "noko serve is not running."

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| The app has one screen, Runs | `odin/cmd/noko-app/screens.odin:9-11` |
| Instances can be listed, shown and removed by an importable package | `odin/instances/service_darwin.odin:147` `execute`, `types.odin` `Operation` |
| Their run history is readable, and changeable under the store's lock | `odin/instances/execution_darwin.odin:70` `execution_transact` |
| Stopping an instance run exists only inside the CLI's `package main` | `visit_cancel`, `odin/cmd/noko/instance_execution_darwin.odin` (private to the file) |
| Running one also exists only there | `run_instance`, same file |
| `noko instance` has no default store | `--store ROOT` "is never inferred" (`instance_darwin.odin`, `INSTANCE_HELP`); `approot.Area` has no instances folder |
| Profiles: list, switch and remove are importable | `odin/localconfig/catalog_darwin.odin` `catalog_observe`, `catalog_change`, `catalog_locator` |
| Settings of a profile: checks and colors | `localconfig.odin` `diagnose`, `set_appearance` |
| `noko serve` owns the worker pool; its settings live only in that process | `odin/webhost/workers_darwin.odin:23`, `docs/migration/noko-worker-settings.md` "Limitations" |
| No client for the worker routes exists | The clients of `odin/webhost` are `probe` (health, overview, GraphQL) and `environment_control` |
| The audit row names `profiles.rs` as the source | That file only reads TOML profiles and looks for `~/.riela`. The Rust desktop never called it (`git grep load_profiles` finds only its test), and its Settings tab was a mock |

An app-owned `webworkers` pool would be useless: a pool does nothing but its own
self-check, and the person wants to see the one in `noko serve`.

## 3. Rust reference: what is kept and what differs

| Rust `profiles.rs` | Here |
| --- | --- |
| Profiles come only from `<app root>/profiles` | Same folder |
| A missing folder is an empty list | Same: no error, a hint instead |
| A strict format; an unknown member is an error | Same, through `localconfig`. The error is shown and nothing is guessed |
| One TOML file per profile, at most 1 MiB, with `name` and `settings.vendor` | Not read. The Odin product keeps profiles in folders with their own strict file (`localconfig`), and routes in the provider settings. Reading a second format would give one profile two meanings |
| `legacy_dir_present`: `~/.riela` is reported and never read | Same: one line in Settings |

`webworkers` semantics, limits (1 to 4 workers) and phases are those of the
served routes. The app adds none.

**Default instance folder.** The app must know where instances are. It reads
`~/.noko/nokoapp/instances`, beside `runs` and `profiles`. The stored format is
unchanged, and the CLI reaches the same store with
`--store "$HOME/.noko/nokoapp/instances" --profile default --scope user`. The app
never creates the folder.

## 4. Invariants

* **S1 The main thread does no IO.** All file, lock and socket work is in the two
  `Source`s.
* **S2 Reads create and change nothing**, in no folder.
* **S3 What was shown is what is changed.** A click carries the stamp of the list
  it was drawn from. The reader refuses another stamp, and the store then
  compares the instance revision, or the catalog revision and active profile, or
  the settings revision, that belonged to that list.
* **S4 Removing and stopping are confirmed** with `appdecide.confirm_step`: once,
  for the subject on screen, only while the latest data still shows it.
* **S5 A run is stopped only by its session, in the folder it was shown in.**
  Session numbers are unique in a store and never reused, but another folder under
  the same path numbers its own. The screen therefore sends the stop key of the
  publication (`Data.stop`): a number issued once, for one folder (device and
  inode), profile, scope, identity, session and run revision. The request also
  carries the row revision of the run. The view, the history read before a
  removal, Remove and Stop are
  pinned to the published folder and refuse another one or a zero pin.
* **S6 An instance with an active run is not removed from the app.** The check and
  the removal are two transactions; a run that starts between them continues, as
  with the CLI, and its history is retired. If the runs cannot be read, nothing is
  removed.
* **S7 No values.** Only names of environment variables, default variables and
  node settings leave the store. The CSRF token of `noko serve` stays in the
  worker's memory, is wiped, and never reaches a snapshot, an error or a log.
* **S8 One detail request at a time**, repeated only after a refusal or a change
  of the list (`screenfence.ask_step`). It cannot spin.
* **S9 Bounded.** 4096 instances (the store's own limit), 5 runs, 256 profiles, 4
  workers. All exchanges with `noko serve` in one read, or in one action, share
  1500 ms, so quitting within `STOP_MS` (3000) works while a server hangs.
* **S10 The image is read only when it changed**, or when the selection, the
  profile or a refresh asks for it.

## 5. Packages

```
odin/appscreens/fence/       screenfence: stamped keys and the detail request (pure)
odin/appscreens/profiles/    screenprofiles: the profile catalog of ~/.noko/nokoapp/profiles
odin/appscreens/instances/   instances_screen: SCREEN "Instances"
odin/appscreens/settings/    settings_screen: SCREEN "Settings", with the workers
odin/webhost/workers_client_darwin.odin   the client of the worker routes (one new file)
```

* `fence` imports only `base:intrinsics` at most. Both screens and the replay
  use it.
* `profiles` exists because both screens need the active profile by the same
  rules.
* The worker client belongs to `webhost`. That package already has the private
  record reader, the bounded loopback dial and the HTTP exchange. The connector
  transport refuses plain loopback outside tests (`Test_Setup`), and a client in
  the screen would be a second HTTP. The file is new, so the web slice's edits do
  not collide.
* Forbidden for all four screen packages: `odin/cmd`, `vendor/raven`.
  `instances_screen` must not import `odin/webhost`.

## 6. Public API

### 6.1 `odin/appscreens/fence` (package `screenfence`)

```odin
INDEX_BITS :: 12
MAX_INDEX  :: 1 << INDEX_BITS       // 4096
MAX_STAMP  :: u64(1) << 44 - 1      // so a key is below 1<<56 (appshell.MAX_TARGET_KEY)
MUTANT     :: #config(FENCE_MUTANT, "")

// stamp << 12 | index. 0, which is never a key, for stamp 0, a stamp above
// MAX_STAMP or an index outside [0, MAX_INDEX).
key_make :: proc "contextless" (stamp: u64, index: int) -> u64
// ok only for a key of exactly this stamp with index < count.
key_open :: proc "contextless" (key, stamp: u64, count: int) -> (index: int, ok: bool)

// The request for the details of the selected row.
Ask :: struct {
	ticket: u64, // the request on its way, 0 none
	asked:  u64, // key of the last accepted request that was not refused, 0 none
}
Ask_Kind  :: enum u8 {Need, Posted, Outcome}
Ask_Event :: struct {
	kind:   Ask_Kind,
	key:    u64,  // Need: key of the selection, 0 none. Posted: the key sent
	shown:  bool, // Need: the data has the details of the selection
	ticket: u64,  // Posted, Outcome
	done:   bool, // Outcome: accepted by the reader
}
ask_step :: proc "contextless" (a: Ask, e: Ask_Event) -> (next: Ask, post: bool)
```

| Event | When | Result |
| --- | --- | --- |
| Need | `ticket == 0`, `key != 0`, not `shown`, `asked != key` | unchanged, `post` true |
| Posted | `ticket == 0`, event ticket not 0, key not 0 | ticket and asked are set |
| Outcome | same ticket, not 0, `done` | ticket 0 |
| Outcome | same ticket, not 0, not `done` | ticket 0, asked 0 |

Every other pair changes nothing and posts nothing. If the hub refuses a post, no
event is sent; the next `Need` tries again. Mutants: `stale_key` (`key_open`
ignores the stamp but still refuses key 0), `ask_repeats` (`Need` ignores `asked`).

### 6.2 `odin/appscreens/profiles` (package `screenprofiles`)

```odin
State :: enum u8 {
	Ready,
	Absent,  // no profile was made yet; the active one is "default"
	Busy,    // another command holds the catalog
	Refused, // problem says why
}
Observed :: struct {
	state:   State,
	catalog: localconfig.Catalog, // Absent: catalog_initial
	problem: appmodel.Problem,    // Refused only
}
observe     :: proc(home: string, out: ^Observed)
// The profiles root. Writes into buf.
root        :: proc(home: string, buf: []u8) -> (string, bool)
```

`observe` (file `profiles_darwin.odin`):

1. `approot.open_explained(home, .Profiles, false)`; close the descriptor on
   Ready. `Absent` gives Absent. `No_Home` gives Refused "HOME is not set.".
   `Unsafe` and `IO` give Refused "The profiles folder cannot be used: <part>
   <approot.cause_text>.", or without a cause "The profiles folder cannot be read."
2. `lc.catalog_observe(root, &out.catalog)`. `.None` is Ready, `.Busy` is Busy.
3. Any other reason: Absent when `!lc.root_adopted(root)`, `lstat` says that
   `root/.profiles` does not exist, and `lc.diagnose` of `lc.resolve(root,
   "default")` has `.Root` Ready and `.Profile` Missing. That is the CLI's rule
   for a fresh folder (`default_provider_apply`) plus the index check. Otherwise
   Refused "The profile settings are damaged or not private. Look in
   ~/.noko/nokoapp/profiles or run: noko doctor".

`noko` has no `profile` command. `noko doctor` without flags checks the profile
`default` of this same folder (`local_main`, `default_profile_locator`). It does
not read the index `.profiles` or other profiles, so the text also names the
folder. `noko config validate` without profile flags would be wrong here: it
checks `config.toml` (`config_file_selected`).

Before step 3 the catalog is reset with `lc.catalog_initial`, so `out` always
holds a valid one.

### 6.3 `odin/webhost/workers_client_darwin.odin`

```odin
WORKERS_CLIENT_LIMIT :: 1500 * time.Millisecond // all exchanges of one call

// What one bootstrap of the running host said. Holds its live token: owned by
// one caller, ended with workers_session_clear, never copied.
Workers_Session :: struct {
	ready:             bool,
	port:              u16,
	token:             [lw.TOKEN_BYTES]u8,
	profile:           [lw.PROFILE_MAX]u8,
	profile_n:         int,
	enabled, writable: bool,
}
Workers_Fault :: enum u8 {
	None,
	Not_Running, // no private record, or nobody listens
	Not_Enabled, // the host has no workers mount
	Read_Only,   // it has no write grant
	Refused,     // 401, 403 or 404 also with a fresh session
	Conflict,    // 409
	Unavailable, // 503
	Timeout,
	Invalid_Reply,
}
Workers_Verb    :: enum u8 {Write, Start, Stop}
Workers_Command :: struct {verb: Workers_Verb, setting: ww.Setting} // setting: Write only

workers_session_clear :: proc(s: ^Workers_Session) // mem.zero_explicit
workers_read :: proc(home: string, s: ^Workers_Session) -> (view: ww.Snapshot, fault: Workers_Fault)
workers_send :: proc(home: string, s: ^Workers_Session, c: Workers_Command) -> Workers_Fault
```

One call, with `started := deadline_now()`:

1. Set SIGPIPE to ignore as `environment_control` does. `read_port(home)`; false
   clears the session and is Not_Running.
2. If the session is not ready or names another port, get a new one: `GET
   /api/v1/bootstrap` with only `Host` and `Connection: close`.
3. No `workers` capability: Not_Enabled. That session is not kept, so a host
   restarted on the same port with workers is seen. A command without
   `workers-write`: Read_Only. Nothing more is sent.
4. Send the request (below). Status 401, 403 or 404 on a session that this call
   did not fetch: clear it and repeat from step 2, once. The host has refused the
   first request, so nothing can happen twice. On a session fetched by this call
   it is Refused.

An exchange is `dial_loopback(port, since)`, then `exchange(socket, request,
body[:], true, since, pending)` with `since = time.tick_add(started,
WORKERS_CLIENT_LIMIT - PROBE_LIMIT)`. The dial, every write and every read count
`PROBE_LIMIT` from `since`, so one budget of 1500 ms covers the whole call,
also a refetched session. The socket stays nonblocking; a short or interrupted
write resumes at its suffix. Close the socket on every path. With `strict` the
exchange accepts only 200, one JSON content type and exact framing. `pending`,
set for a command, also admits 202 under the same demands, and that reply counts
only if its body is a valid snapshot (see Decoding). Mapping of the result:

| Result | Fault |
| --- | --- |
| `.None` | None. A command answered 202 whose document does not decode is Invalid_Reply |
| `.Refused` | Not_Running |
| `.Timeout` | Timeout |
| `.Status` 401, 403, 404 | step 4 |
| `.Status` 409, 503 | Conflict, Unavailable |
| all others | Invalid_Reply |

A click on a shown host uses `workers_send_bound(home, s, c, seen)`, where
`seen = workers_observation(s)` was taken with the shown state. Every fetch of a
session gives it a new nonzero observation. The bound send never fetches and
never sends twice. An absent or different observation, another published port or
a 401, 403 or 404 is Refused; read again and ask again.

Requests are written into a `[1024]u8` buffer by one procedure, so a test can
compare them:

```
GET /api/v1/settings/workers HTTP/1.1
Host: 127.0.0.1:PORT
X-Noko-Profile: PROFILE
Origin: http://127.0.0.1:PORT
X-Noko-CSRF: TOKEN
Connection: close
```

`PUT` to the same path, and `POST` to `/start` and `/stop`, add
`X-Noko-Workers-Write: 1`, `Content-Type: application/json` and
`Content-Length`. The body is `{"enabled":true,"count":3}` or `{}`. Use
`lw.WORKERS_PATH`.

Decoding:

* **Bootstrap** (buffer `lw.BOOTSTRAP_BUF`): valid UTF-8 JSON object;
  `csrfToken` passes `lw.probe_token_ok`, `profile` passes `lw.profile_valid`,
  `server.boundPort` is the dialed port, `capabilities` is an array of strings.
  Destroy the parsed value.
* **Snapshot** (buffer 512): parse the ten members into `ww.Snapshot`
  (`owned` stays 0), refuse integers out of range (`count` 1 to 4, `live` at most
  `count`, `queued`, `busy`, `completed` 0 or 1) and unknown phase or failure
  names (search `workers_phase` and `workers_failure`), then require that
  `workers_document` of the result equals the received bytes. That makes the
  decoder strict without a second grammar.

`core:encoding/json` strings hold the token. Parse with an arena over a local
`[8 * 1024]u8` buffer and wipe that buffer, the request and the reply with
`mem.zero_explicit` on every path (`defer` over locals).

### 6.4 `odin/appscreens/instances` (package `instances_screen`)

```odin
MAX_ROWS :: 4096 // both scopes; the store holds no more
MAX_RUNS :: 5
FOLDER   :: "/.noko/nokoapp/instances"
MUTANT   :: #config(INSTANCES_SCREEN_MUTANT, "")

Row :: struct { // plain values, compared with ==
	scope:          instances.Scope,
	identity:       instances.Text,
	name:           instances.Text, // empty when never given
	workflow:       instances.Text,
	workflow_scope: instances.Workflow_Scope,
	revision:       u64,
}
Run :: struct {session, revision: u64, phase: instanceexecution.Phase}
Detail :: struct {
	present:     bool,
	scope:       instances.Scope,
	identity:    instances.Text,
	environment: Names, // key names only
	variables:   Names,
	nodes:       Names,
	runs:        [MAX_RUNS]Run, // newest first, without retired ones
	run_count:   int,
	total:       int,           // all runs that are not retired
}
Names :: struct {text: [512]u8, n: int, count: int} // "A, B, C", cut at a name with "…"
Data :: struct {
	stamp:   u64,   // changes exactly when rows, profile or store folder change; from 1
	profile: instances.Text,
	folder:  Folder,
	rows:    []Row, // user then project, each in identity order
	detail:  Detail,
	stop:    u64,   // key that stops the newest active run, 0 none, never issued twice
}
Folder :: enum u8 {Ready, Absent}

VERB_SHOW   :: u8(1) // key: screenfence key of a row
VERB_REMOVE :: u8(2) // key: screenfence key of a row
VERB_STOP   :: u8(3) // key: Data.stop
Code :: enum u8 {Done, Stale, Running, Settled, Busy, Unreachable, Uncertain, Failed}

Place :: enum u8 {Ready, Absent, Refused}
Stamp :: struct {device, inode, size: u64, seconds, nanoseconds: i64}
Who   :: struct {profile: string, scope: instances.Scope, identity: string, root: instances.Root_Pin}

// The effects of the reader. Production binds screenprofiles, instances and runhost.
Store :: struct {
	user:    rawptr,
	profile: proc(user: rawptr, home: string, out: ^screenprofiles.Observed),
	place:   proc(user: rawptr, home: string, problem: ^appmodel.Problem) -> (Place, Stamp, instances.Root_Pin),
	view:    proc(user: rawptr, home, profile: string, want: instances.View_Want, root: instances.Root_Pin, a: mem.Allocator) -> instances.View,
	runs:    proc(user: rawptr, home: string, who: Who, detail: ^Detail, a: mem.Allocator) -> instances.Error,
	remove:  proc(user: rawptr, home: string, who: Who, revision: u64, a: mem.Allocator) -> instances.Error,
	stop:    proc(user: rawptr, home: string, who: Who, run: Run, a: mem.Allocator) -> Code,
}
native_store :: proc() -> Store
reader_open  :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool)
reader_read  :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status
reader_act   :: proc(r: ^Reader, action: appmodel.Action) -> u8
reader_close :: proc(r: ^Reader)
SCREEN :: appshell.Screen{...} // id "instances", 2000 ms visible, 3600000 ms hidden, no menu
```

A hidden window needs no fresh list, because the status menu shows nothing of
this screen. `hub_set_visible(true)` makes the section due at once.

**Reader state:** the store, `home` (borrowed from `Env`), the allocator, `rows:
[dynamic]Row` and `next: [dynamic]Row`, `profile`, `folder`, `stamp: u64`,
`image: Stamp`, `valid: bool`, `want: {set, scope, identity}`, `detail`,
`detail_done: bool`, and a scratch `virtual.Arena` for the stop path. No pointer
into a `View` or a `Result` is kept.

**`reader_read`**

1. `store.profile`. Refused: copy its problem, `valid = false`, Failed. Busy:
   keep the profile of the last good read; before the first one Failed with "The
   profiles are in use by another command." The profile name is the active one.
2. `store.place`. Refused: Failed. The stamp is taken before any image is read,
   so a change during the read is seen next time.
3. If `valid`, not `full`, the same profile, folder, image stamp and folder pin,
   and `detail_done`: Unchanged. (`read_always` skips this test.)
4. Ready: one `view` of both scopes and, when `want` is set, its instance, all
   from one image under the folder pin (Absent: no rows, no call). Then look at
   `stop` (set: `valid = false`, Unchanged). More than `MAX_ROWS`: problem "There
   are too many instances." A view of another profile, or a found instance that
   is not the wanted one, is "The instances changed while they were read." The
   rows are staged in `next` in the view's order, user then project, and the view
   is released once on every path. When only the selection changed, `next` must
   equal the kept rows: new detail is never put beside rows it does not match.
5. If the rows, the profile or the folder pin differ from the kept ones, or
   nothing was published yet, `stamp += 1` and swap. Equal rows of another folder
   are other rows.
6. Detail: the view's `found` and `selected` must agree with the place of `want`
   in the rows. Not found: empty. Found: the environment names, the default and
   node key names, and the newest `MAX_RUNS` of the runs that are not retired,
   newest first, with their full count. No second store call. If anything was
   read, `store.place` again: another place, stamp or folder pin means nothing
   that was read is kept or published, `valid` stays false and the read is Failed
   with "The instances changed while they were read." A replacement that no stamp
   shows publishes one whole image or is refused by step 4.
7. Draft a `Data`, copy rows and detail into the draft's arena, set `valid` and
   `detail_done`, Published. When nothing differs from the last publication,
   Unchanged. A failed allocation: `valid = false`, "Not enough memory.", Failed.

`valid` becomes true only at the end of a complete read, so any failure is read
again after the period.

**`reader_act`**

* `VERB_SHOW`: `key_open(key, r.stamp, len(rows))`, else Stale. Copy scope and
  identity to `want`, `detail_done = false`, Done. The hub reads next.
* `VERB_REMOVE`, in this order, each step ending the action when it refuses:
  1. `key_open`, else Stale.
  2. `valid = false`: whatever follows, the list is read again.
  3. `store.runs` into a local `Detail`, and check its error first. Anything but
     `.None` returns without calling `store.remove`: `.Busy` Busy, `.Not_Found`
     Stale, all others Failed. An empty `Detail` after an error says nothing about
     runs (S6).
  4. A first run that is active (`instanceexecution.active`) is Running.
  5. `store.remove` with the row's revision. `.None` Done, `.Stale` and
     `.Not_Found` Stale, `.Busy` Busy, `.Indeterminate` Uncertain, others Failed.
* `VERB_STOP`: the key must be that of the last publication and its newest run
  active, else Stale. `store.stop` with that `Run` and the pinned folder.
  `valid = false`. No key is issued after `MAX_TARGET_KEY` of them, or for a
  session above it.
* Another verb: `appmodel.CODE_UNSUPPORTED`.

**`store_darwin.odin`**

* `place`: `approot.open_explained(home, .App, false)`, close. Absent is Absent.
  A refusal is "The instances folder cannot be used: …" as in 6.2. Then `lstat`
  `home + FOLDER`: `ENOENT` is Absent, a link or no folder is Refused. `lstat`
  `…/instances.img`: missing gives a zero stamp and Ready.
* `view`: `instances.read_view(root, profile, want, &held, a)` with `held` a copy
  of the pin; a zero pin is `.Unsafe`. Released with `instances.view_release`.
  `remove` is `instances.execute` with `.Remove` (`expected = revision`).
  Errors as problems: `.Unsafe` "The instances folder changed or is not safe to
  use." (the store does not say whether the folder was replaced under the pin or
  is unsafe, so no cause is named), `.Corrupt` and `.Unsupported` "The instance
  store cannot be read by this version.", `.Busy` "The instance store is in use
  by another command.", others "The instances cannot be read."
* `runs` (only before a removal): `execution_transact(target, identity, false, nil, &call, visit_runs, a)`.
  The visitor copies the newest runs that are not retired out of `p.history`
  (`#reverse for`), counts them and returns no change. It leaves names alone.
  `execution_transact` returns `.None` for an identity that does not exist or was
  removed and only leaves `p.live` false. The visitor notes that, and `runs` then
  returns `.Not_Found`. An error of the transaction is returned as it is.
* `stop`: `execution_transact(…, true, …, visit_stop, a)`. `visit_stop` is
  `visit_cancel` of the CLI step by step: context from the view (`live`, `row`,
  `birth`, `selection`, `next`, the held and the addressed record); `journaled`
  from `runhost.pinned_journaled(root/run-SESSION, session)`;
  `instanceexecution.decide` with `.Cancel`; `runhost.pinned_cancel`; on
  `.Settled` the phase from `runhost.pinned_observe` with the record's digests.
  No reason label is stored.
  Codes: `.Requested` Done; `.Settled` with a confirmed phase Settled, and the
  phase is stored; unconfirmed Uncertain; `.Unavailable` and `.Failed`
  Unreachable. Refusals: `.Settled` Settled; `.Not_Found`, `.Stale` Stale;
  `.Unavailable` Unreachable; others Failed. Errors of the transaction: `.Busy`
  Busy, `.Indeterminate` Uncertain, others Failed. A transaction error replaces a
  code that the visitor set.
  Inside the visitor `context.allocator` is the scratch arena for the `runhost`
  calls, which were written for a process that ends. Reset it after the action.
  Like the CLI this holds the store's writer lock for about a second.

**Drawing.** Header 64 with "Instances" and "Profile P, N instances"; a problem
line of 32 when there is one; the list, 44 per row; a detail panel of 176; a bar
of 56. Row columns: name (or the identity), workflow, scope (`user`, `project`),
"revision N". The panel has "<identity> runs <workflow>", "Environment: A, B",
"Variables: …", "Node settings: …" (only those with names), and up to five lines
"Run 12  running". While the detail is on its way it says "Loading…". An instance
without runs says "No runs yet."

The selection is scope and identity, not an index. Its index is kept with the list
stamp it was found in, also when it is -1 (not listed): a `Data` event of the same
stamp compares no row, and a new stamp tries the old place before it searches. The
reader keeps the place of the wanted instance the same way, starting from the
index `VERB_SHOW` decoded, and commits it only with a read that completes. Up and
Down step and reveal it.
The bar has one button, at the right edge:

* the newest run is active: **Stop run**;
* otherwise, when the detail is present: **Remove**.

`Confirm.run` is the subject: the row key for Remove, `Data.stop | 1 << 62` for
Stop. Without a stop key there is no Stop button. `live` for Remove: the key
opens with the data's stamp and the detail shows no active run. For Stop: the key
is still `Data.stop` and the newest run is active. The removal question names the
scope and identity, and the label too when it differs: `Remove user instance
"Nightly" (a1)?`. It is shown whole or without **Yes**.

The detail panel has only the space below the header and the problem line and
above the bar, and clips its lines there. While armed the bar shows the question,
**Keep** where the button was and **Yes, remove** or **Yes, stop** to its left.
Escape, another selection and `Hidden` are `Back`; Return confirms only in Ready
and without repeat, as in Runs.

`need(s, v)` runs after each selection, `Data` and `Outcome`: it sends `Need` with
the key of the selected row and posts `VERB_SHOW` when told to. A `Stale` outcome
sends `Outcome{done = false}` first. When the hub refuses that post, because other
screens' actions fill the queue, the next `Shown` runs `need` again: the shell
remembers the refusal and draws one frame when an outcome has freed room, and
each shown frame tries once.

| Situation | Text |
| --- | --- |
| Folder absent or no rows | No instances in profile P. Create them with: noko instance create --store ~/.noko/nokoapp/instances … |
| Remove Done | Removed NAME. |
| Stop Done | Stop requested. Run N ends after its current work. |
| Settled | Run N has already ended. |
| Stale | NAME changed. Look at it again and repeat. |
| Running | NAME has a run. Stop it first. |
| Busy | The instance store is in use. Try again. |
| Unreachable | Run N could not be reached. Try again. |
| Uncertain | The result is not known. Look at the list again. |
| Failed | The change failed. Nothing is known to have changed. |
| `view_post` refused | Too many requests are waiting. Try again. |

NAME and N are those of the confirmed subject, copied when the prompt was armed.

### 6.5 `odin/appscreens/settings` (package `settings_screen`)

```odin
MUTANT :: #config(SETTINGS_SCREEN_MUTANT, "")

Folder_View :: struct {leaf: localconfig.Leaf, standard: bool, status: localconfig.Check_Status}
Profile_Part :: struct { // compared field by field; everything a click can change
	state:             screenprofiles.State, // never Busy
	problem:           appmodel.Problem,
	catalog_revision:  i64,
	active:            int,
	count:             int,
	names:             [localconfig.CATALOG_MAX_PROFILES]localconfig.Profile_Name,
	has_settings:      bool,
	settings_revision: u64,
	color:             localconfig.Color,
	runs, artifacts:   Folder_View,
	legacy:            bool, // ~/.riela is a folder
}
Workers_Part :: struct {
	fault:     webhost.Workers_Fault,
	profile:   [localweb.PROFILE_MAX]u8, // the profile noko serve runs with
	profile_n: int,
	writable:  bool,
	view:      webworkers.Snapshot, // fault None only
}
Data :: struct {
	stamp:    u64, // changes exactly when profiles changes; from 1
	profiles: Profile_Part,
	workers:  Workers_Part,
}

VERB_USE     :: u8(1) // key: screenfence key of a profile
VERB_REMOVE  :: u8(2) // key: screenfence key of a profile
VERB_COLOR   :: u8(3) // key: key_make(stamp, int(color)), Light, Dark or System
VERB_WORKERS :: u8(4) // key: enabled << 3 | count, count 1 to 4
VERB_START   :: u8(5) // key 0
VERB_STOP    :: u8(6) // key 0
Code :: enum u8 {Done, Stale, Busy, Refused, Uncertain, Failed, Not_Running, Not_Allowed, Conflict}

Store :: struct {
	user:     rawptr,
	observe:  proc(user: rawptr, home: string, out: ^screenprofiles.Observed),
	diagnose: proc(user: rawptr, home, profile: string) -> (localconfig.Diagnosis, bool),
	legacy:   proc(user: rawptr, home: string) -> bool,
	change:   proc(user: rawptr, home: string, input: localconfig.Catalog_Input) -> localconfig.Catalog_Reason,
	color:    proc(user: rawptr, home: string, seen: localconfig.Observed_Selection, color: localconfig.Color) -> localconfig.Reason,
	workers:  proc(user: rawptr, home: string, s: ^webhost.Workers_Session) -> (webworkers.Snapshot, webhost.Workers_Fault),
	command:  proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command, seen: webhost.Workers_Observation) -> webhost.Workers_Fault,
}
native_store, reader_open, reader_read, reader_act, reader_close // as in 6.4
SCREEN :: appshell.Screen{...} // id "settings", 2000 ms visible, 3600000 ms hidden, no menu
```

`Reader` is heap allocated and owns two `Profile_Part` (last and next), one
`Observed` and the `Workers_Session`; `reader_close` clears the session before
the memory is freed. These values are large: never return or pass them by value.

**`reader_read`**

1. `store.observe`. Busy: the last profile part stays as it is, without a problem;
   before the first good read it is Refused with "The profiles are in use by
   another command." (`busy_clears` always does the latter.) Refused: the part has
   only the state and the problem. Absent: the single name `default` and no
   settings. Ready: names, active index, revision, then `diagnose` of the active
   profile; false leaves `has_settings` false.
2. `stop` set: Unchanged. Then `legacy`, then `store.workers`.
3. A profile part that differs gives `stamp += 1`. Nothing differs from the last
   publication: Unchanged. Else draft `Data` and Published.

It never returns Failed except for memory: a damaged profile folder must not hide
the workers, so its problem is in the data. An idle pool
gives the same `webworkers.Snapshot` every time, so it publishes nothing.

**`reader_act`**

* `VERB_USE`, `VERB_REMOVE`: state Ready and `key_open(key, stamp, count)`, else
  Stale. Remove of the active profile is Refused. `Catalog_Input` has the kept
  catalog revision and the kept active name. `.None` Done, `.Conflict` Stale,
  `.Busy` Busy, `.Uncertain` Uncertain, `.Invalid_Operation` and `.Exhausted`
  Refused, `.IO` Failed.
* `VERB_COLOR`: `key_open(key, stamp, 4)`, index 1 to 3, `has_settings`, and a
  fresh `observe` that agrees. The store is told the kept catalog revision, active
  name, profile generation and settings revision, and writes only while the root
  still selects them. `.Stale`,
  `.Bad_Profile` and `.Missing` are Stale; `.Busy`, `.Uncertain` alike; others
  Failed.
* `VERB_WORKERS`: refuse a key above 12 or a count outside 1 to 4 with Failed.
  It, `VERB_START` and `VERB_STOP` call `command` with the observation of the host
  that was on screen. None Done, Not_Running the same, Refused Stale (the host is
  another one; nothing is repeated), Not_Enabled and Read_Only Not_Allowed, Conflict the same, Timeout and
  Invalid_Reply Uncertain, Unavailable Failed. Their keys carry the host stamp
  (below).

`store_darwin.odin`: `diagnose` takes the locator from
`lc.catalog_locator(root, profile)`; `color` is `lc.set_observed_appearance`;
`command` is `webhost.workers_send_bound`. `change` is `lc.catalog_change` with a local
result. `legacy` is `stat` of `home/.riela` and tests for a folder. Another
process can make a profile active between `observe` and `diagnose`; the next read
corrects the picture, and S3 protects changes.

**Drawing.** Tops for the area at 0 without a problem line (32 high, below the
header, for `profiles.problem`):

| Part | Height |
| --- | --- |
| Header: "Settings", "Profile P, revision R"; when `legacy`: "~/.riela is present. Noko does not read it." at the right | 64 |
| "Web console colors" with **System**, **Light**, **Dark** (96 x 32 each); the stored one is marked, Unset counts as System; without settings no buttons | 44 |
| "Runs folder  runs  ready" and "Artifacts folder  artifacts (standard)  missing" | 56 |
| Workers: a line, then **1** **2** **3** **4** (40 x 32), **Enable** or **Disable**, **Start** or **Stop**. In an area below 448 wide Start stands below the counts (116 high) and Stop, which has no counts, in their place | 76 or 116 |
| "Profiles" | 36 |
| The list of profiles, 36 per row, "in use" at the active one | rest |
| Bar | 56 |

The parts above the list are drawn inside a clip that ends at the bar, so a low
window cuts them. The app's own theme toggle is separate and not stored; the
label says "Web console colors" for that reason.

Workers line: None by phase: "Stopped.", "Starting: L of C ready", "Running: L of
C ready." plus "Self-check result R." when completed, "Stopping…"; a failure adds
"Last start failed: a worker could not be created", "… did not get ready in time"
or "… ended by itself". Not_Running "noko serve is not running.". Not_Enabled
"Workers are off. Start noko serve with NOKO_WORKERS_PROFILE set to its profile."
Read-only adds "Changes need NOKO_WORKERS_WRITE_PROFILE." Timeout "noko serve does
not answer." Others "noko serve gave an unexpected answer."

Buttons exist only when `writable`, the fault is None and no worker command is on
its way (`workers_ticket == 0`): counts and Enable or Disable in Stopped, Start in
Stopped when enabled, Stop in Starting and Running. A count keeps `enabled`,
Enable keeps the count. While a command is on its way the line stays and clicks
do nothing. After Done or Uncertain it stays on its way until a successful read
that ran after it (`view_acted` at least the ticket, no problem), since the
buttons on screen are still those of before. Any other code ends it at once.

The worker keys carry a host stamp of their own. It changes with the port,
profile, write grant and observation of the session and with the observed `enabled`, `count`,
phase, pool generation and fault, also when the read cannot publish. So a click
on an older button cannot come to mean another command. Only observed changes
count.

Use, the colors and the worker buttons act only on a presented frame
(`view_presented`), and Use not while a removal is asked. A button that is not
whole inside its clip, header or bar, is not drawn and has no target.

Bar, for a selected profile that is not active: **Use this profile** at the left
place, **Remove** at the right edge. Remove is confirmed as in 6.4 ("Remove
profile work?", "Its settings are no longer reachable."), **Keep** at the right
edge. Use is not confirmed, because it is undone with one click. The selection is
a name. Notes: Done "Profile P is in use.", "Removed profile P.", "Colors
changed."; Stale "The settings changed. Look again and repeat."; Busy "The
profiles are in use. Try again."; Refused "This change is not possible.";
Uncertain "The result is not known. Look again."; Conflict "The workers are
starting or stopping. Try again."; Not_Running and Not_Allowed as in the line.

## 7. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| Both Readers | worker | `reader_close` at the end of `hub_run` |
| `instances.Result` | the reader call that asked for it | `result_release` before the next store call |
| `Data`, rows | the draft's arena | with the snapshot |
| Workers_Session | settings Reader | cleared by `reader_close`, on a refusal and on a new port |
| Scratch arena | instances Reader | reset after each stop, destroyed on close |
| Screen states | shell | `destroy` |

* `reader_open` that fails half way calls `reader_close`, which accepts a partly
  built reader. `virtual.arena_destroy` of an arena that was not made is safe.
* The image of a store can be 64 MiB. It is read at most four times per change,
  on the worker. Another screen waits for that time; the window does not.
* `noko serve` can be replaced by another process on the same port. The client
  sends only the token that this same port just gave it.
* `catalog_observe` holds the profile lock for a few milliseconds every two
  seconds while the window is visible. A CLI writer waits up to two seconds.
* If a CLI command holds that lock for long, the worker can wait two seconds, and
  a quit in that moment can exceed `STOP_MS` and exit 1, as with a run being
  cancelled.

## 8. Files

New: `odin/appscreens/fence/{fence.odin,fence_test.odin,ask.qnt,proofs/Key.lean,replay/main.odin}`,
`odin/appscreens/profiles/profiles_darwin.odin`,
`odin/appscreens/instances/{instances,reader,store_darwin,view}.odin`, `instances_test.odin`,
`odin/appscreens/settings/{settings,reader,store_darwin,view}.odin`, `settings_test.odin`,
`odin/webhost/workers_client_darwin.odin`, `odin/webhost/workers_client_test.odin`,
`tests/app_instances/{gate.py,mutants.py,driver/main.odin}`.

Changed: `odin/cmd/noko-app/screens.odin` (two imports, two lines),
`ODIN-PACKAGES.md` (four lines in "Noko app"), `mise.toml` (one task, one entry in
`tasks.test`), this file. Nothing in `vendor/`, `flowplan`, `flowrun`, `runhost`,
`runstore`, `planhost`, `appshell`, `appmodel` or `cmd/noko`.

`verify:app-shell` stays as it is. Its `-vet-packages` list does not name the new
packages; `verify:app-instances` builds `noko-app` with the full list.

## 9. Lean and Quint

**`fence/proofs/Key.lean`** (core Lean, no `sorry`, no axiom). `key` mirrors
`key_make` over `Nat`:

```lean
def key (stamp index : Nat) : Nat := stamp * 4096 + index
theorem index_back (h : i < 4096) : key s i % 4096 = i
theorem stamp_back (h : i < 4096) : key s i / 4096 = s
theorem key_inj (hi : i < 4096) (hj : j < 4096) (h : key s i = key t j) : s = t ∧ i = j
theorem key_fits (hs : s < 2^44) (hi : i < 4096) : key s i < 2^56
theorem key_positive (h : 0 < s) : 0 < key s i
```

All follow by `unfold key` and `omega` (write `2^44` and `2^56` with `simp only
[Nat.reducePow]` first, as in `Rows.lean`). They say that a key of another list
never opens as one of this list, and that it is a valid shell target. The Odin
code uses a shift and a mask, which equal these for values in range.

**`fence/ask.qnt`**. Identities 1 and 2. State: `a` (ticket, asked), `ev` and
`post` of the last step, `selected` (0 to 2), `seen` (stamp and detail identity of
the data on screen), `list` (the reader's stamp, 1 to 3), `want` and `read` (the
reader's request and the detail it last published), `flight` (set of ticket and
key), `nextTicket`, `posts`, `refusals`, `moves` (selections, and changes of
`seen.stamp`). A key is `stamp * 10 + identity`.
Actions, each with one event for `ask_step` or the event kind `none`:

* `select(i)`: `selected' = i`, then Need as its own step (`need`).
* `need`: Need from `selected`, `seen`; when it posts, the step `posted` or the
  step `hubFull` (kind `none`) must follow, held by a variable `posting`.
* `change`: `list' = list + 1` while below 3; `seen` follows with `take`.
* `take`: `seen' = { stamp: list, detail: read }`.
* `answer(t)`: the reader handles a flight: same stamp gives `want' = identity`,
  done; else not done. As in the shell, the data of the newer list is taken before
  the outcome is delivered, so `answer` also sets `seen.stamp' = list`.
* `load`: `read' = want`.

Invariant `safe`: `flight.size() <= 1`; the open flight has the ticket `a.ticket`,
and `a.ticket` is 0 exactly when there is none; a step that posts never has the
key `a.asked`; `posts <= moves + refusals`. The last one is S8: a request is sent
again only after the person selected, the list changed, or the reader refused. A
bound without `moves` would be false, because a person can select back and forth.
Bound `moves` by 6 in the actions, so the state space stays small.
Witnesses: `detail_run` (select, need, posted, answer, load, take, need: no
post), `answered_waits_run` (after a done answer and before the load, Need does
not post), `stale_run` (change between posted and answer; the next Need posts the
new key), `back_and_forth_run` (1, 2 while the first is open, then 1; both are
answered), `full_hub_run`.

`fence/replay/main.odin` feeds `ev` of every step to `ask_step` and compares
ticket, asked and `post`, in the form of `odin/appshell/decide/replay`.

The confirmation is the proved and modeled `appdecide.confirm_step`; it is not
modeled again. The models say nothing about files, threads or sockets.

## 10. Acceptance tests

Expected values come from this section. No test waits for a fixed time. Fakes
count their calls. Tests with a real folder use a new one below `TMPDIR` and pass
its `realpath`, because `localconfig` and `instances` refuse linked spellings.

**`screenfence`, 6 tests**

1. `key_round_trip`: (1, 0) gives 4096, (1, 5) 4101, (3, 4095) 16383,
   (`1<<44 - 1`, 4095) `1<<56 - 1`; each opens again.
2. `key_refuses`: stamp 0, stamp `1<<44`, index -1 and 4096 give 0; key 0 never
   opens; index 5 with count 5 does not open.
3. `key_is_fenced`: 4101 opens with stamp 1 and not with 2 (count 10).
4. `ask_path`: Need posts, Posted, Need silent, Outcome done, Need silent while
   not shown.
5. `ask_table`: each kind for ticket 0 or 7, asked 0, 4101 or 4102, key 0 or 4101,
   shown, event ticket 0, 7 or 8, done; against literal rows of the table in 6.1.
6. `ask_stale_retries`: a refused outcome makes the next Need post, once.

**`webhost`, 4 tests of the client** (selected by name)

1. `workers_client_requests`: the four requests byte for byte, port 4100, profile
   `team`, a token of 64 `a`.
2. `workers_client_bootstrap`: the output of `lw.bootstrap_body` with
   `{Workflows, Workers, Workers_Write}` is accepted and sets both flags; without
   `Workers_Write` only one. Refused: another bound port, a token with one capital
   letter, a cut document, profile `../x`.
3. `workers_client_snapshot`: `{"enabled":true,"count":3,"phase":"running","generation":1,"live":3,"queued":0,"busy":0,"completed":1,"result":6,"failure":null}`
   decodes to these values. Refused: `count` 5, `live` 4, an unknown phase, a
   repeated member, a space after a comma, another order.
4. `workers_client_faults`: the table in 6.3 as literals, for read and command.

**`instances_screen`, 15 tests**

1. `lists_both_scopes`: two user and one project instance; order, columns, stamp 1.
2. `image_read_on_change`: 10 reads give 1 `view` call; a new image stamp 2.
   `read_across_images_is_refused`: an image or folder replaced while the view is
   read gives no publication and no new stamp; so do a view of another profile,
   row or index. An image that is there only while one view reads it, with equal
   probes, gives a publication of one image whole or, with kept rows that differ,
   none. The next read is coherent and an idle read reads nothing.
3. `absent_and_refused`: Absent publishes no rows; Refused fails with the text and
   the next good read publishes.
4. `profile_change_reloads`: the other profile's rows, a new stamp.
5. `detail_follows_request`: Show, then names "A, B" without the values the fake
   holds, five of seven runs, newest first, total 7, stamp unchanged.
6. `show_is_fenced`, 7. `remove_is_fenced`: a list change between publication and
   action gives Stale, `want` unchanged, 0 `remove` calls; the fake gets the
   revision of the shown row otherwise.
8. `remove_refuses_running`: active newest run: Running and 0 calls.
9. `stop_is_fenced`: a key that was not issued gives Stale and 0 calls; the
   current one passes session and revision. A replaced folder, published or not,
   refuses the earlier key, also after returning to the first folder.
10. `native_stop_without_journal`: a real store in a new folder, made with
    `instances.execute` and `execution_transact` (Reload, Run, Start) from a
    literal plan. `stop` gives Unreachable and the record is still running. `place`
    is Absent before and Ready after; the folder's files are unchanged by reads.
    `runs` gives `.None` with one run for the instance and `.Not_Found` for an
    identity that was never created.
11. `remove_flow`: through the shell, as `cancel_flow` of Runs: select, detail,
    Remove, Yes. One action, note "Removed nightly."
12. `double_click_is_safe`: two clicks at the button before a draw, one after:
    nothing is queued and the prompt is closed.
13. `visible_rows_only`: 1380 x 840 with 4096 rows: exactly 13 row targets
    (544 / 44 = 12.4), and the same commands and labels as with 100 rows.
14. `allocation_failures`: `reader_open`, `reader_read` and a Show (with a run, so every view allocation) with an
    allocator that fails at each allocation in turn: no leak, and the next read
    with memory publishes.
15. `remove_needs_runs`: the fake's `runs` returns an error and leaves the detail
    empty: `.Busy` gives Busy, `.Not_Found` Stale, and `.IO`, `.Resource`, `.Unsafe`
    and `.Corrupt` Failed. Each time 0 `remove` calls, and the next read that is
    not `full` calls `view` again. With `.None` and no run there is 1 `remove` call.

**`settings_screen`, 14 tests**: `profiles_read`; `absent_profiles`;
`busy_keeps_profiles`; `refused_keeps_workers`; `unchanged_not_published` (10
reads, 1 publication; a worker change publishes with the same stamp);
`use_is_fenced` (revision and active name of the shown list; an old key gives
Stale and 0 calls); `remove_active_refused`; `color_sends_revision`;
`workers_lines` (every fault, phase and failure to its literal text);
`workers_commands` (count 3 while enabled gives key 11 and `{true, 3}`; keys 0, 5,
8, 13 are refused; buttons per phase); `remove_flow`; `double_click_is_safe`;
`visible_rows_only` (256 profiles: 840 - 64 - 212 - 56 = 508, 508 / 36 = 14.1, so
exactly 15); `native_profiles` (a new root: Absent; after `lc.init` Ready with
`default`; after a `catalog_change` create and `VERB_USE` the new one is active;
`catalog_observe` agrees; an index `.profiles` (0600) with the bytes `{` is Refused
with the last text of 6.2; a 0755 root is Refused with "must be private (mode
0700)").

**`tests/app_instances/gate.py`** imports `Box`, `require`, `equal` and `quint`
from `tests/app_shell/check.py`.

* `model REPLAY DIR`, in the form of `traces_of` and `model` of the shell's check:
  witnesses and 20 random traces of `ask.qnt`, the invariant
  over 2000 samples of 30 steps, the replay of all traces, and a copy of the model
  whose Need ignores `asked`, which must violate `safe` with a repeated post of the
  answered key.
* `run DRIVER NOKO_APP NOKO DIR`, each with a private HOME:
  * `instances`: the check makes `~/.noko/nokoapp/instances` (0700), and
    `noko instance create` makes `nightly` (user) and `team` (project) from the
    literal plan `daily`; `noko instance run` runs `nightly` once after `reload`.
    The driver prints both rows and, after Show, run 1 `completed`. It removes
    `team`. Then `noko instance show` must exit 1 with no output and exactly
    `noko: instance: NotFound revision=2` for `team`, and `nightly` is unchanged.
  * `stop`: the driver reserves and starts session 2 through
    `instances.execution_transact`, runs it with `runhost.pinned_execute` and does
    not settle it, which is what a CLI killed at the last moment leaves behind. It
    waits until the app data shows run 2 `running`, posts `VERB_STOP` and prints
    the code, which must be Settled. `noko instance executions` then says
    `completed` for 2.
  * `profiles`: the check makes `~/.noko/nokoapp/profiles` (each folder 0700, HOME
    as its `realpath`), because `localconfig.init` does not create its root. Then
    `noko config init --profile-dir HOME/.noko/nokoapp/profiles --profile default`
    must exit 0; both flags are needed, without them it writes `config.toml`. The driver
    creates `work` with `lc.catalog_change`, uses it, sets Dark, uses `default`
    again and removes `work`, all through the hub, and prints the data after each.
  * `workers`: `noko serve --port 0` with both worker variables; the driver sends
    count 3 with enabled, start, waits for running, stop, waits for stopped, and
    prints phase, live and result: running 3 6. Then without the write variable:
    `writable` false and Not_Allowed. Then without `noko serve`: Not_Running. Then
    a listener of the check that accepts and stays silent, named by a private
    record: Timeout, and `appservice.shutdown(…, 3000)` returns true.
  * No output contains the token or a value of an environment variable. The check
    gives `nightly` the variable `GATE_NAME` with a marker value, by one
    `updateWorkflowInstance(input)` with `configuration.environmentVariables` to
    `noko instance serve --once --allow write --historical` on loopback. The
    driver output must have `GATE_NAME` and not the marker.
  * `entry`: `noko-app --help` exits 0 and changes nothing below HOME.

  * `session` and `records`: the shared controls of `noko-app-shell.md`, section 10.

The driver refuses a HOME that is no private child of its scratch folder, as that
of the shell does, and never opens a window.

**Mutation controls** (`mutants.py`, through `tests/app_shell/harness.py`; a clean
run of the kept test binaries before and after). Each fails exactly:

| Define | Package | Must fail |
| --- | --- | --- |
| `FENCE_MUTANT=stale_key` | fence | `key_is_fenced` |
| `FENCE_MUTANT=stale_key` | instances | `show_is_fenced`, `remove_is_fenced` |
| `FENCE_MUTANT=ask_repeats` | fence | `ask_path`, `ask_table`, and the replay of `answered_waits_run` |
| `INSTANCES_SCREEN_MUTANT=read_always` | instances | `image_read_on_change`, `read_across_images_is_refused` |
| `INSTANCES_SCREEN_MUTANT=remove_unread` (ignores the error of `store.runs`) | instances | `remove_needs_runs` |
| `SETTINGS_SCREEN_MUTANT=busy_clears` | settings | `busy_keeps_profiles`, `one_write_at_a_time` |

## 11. mise task

Add at the end of `mise.toml`, and `"verify:app-instances"` at the end of the
`depends` list of `[tasks.test]`:

```toml
[tasks."verify:app-instances"]
description = "Verify the Instances and Settings screens of the Noko app: package boundaries, Lean keys, Quint detail request with production replay, unit tests, real instances, profiles and workers of a loopback noko serve in private homes, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/appscreens/fence --forbid vendor --forbid odin/appmodel --forbid odin/appshell
python -B "$deps" odin/appscreens/profiles --require odin/localconfig --require odin/approot --forbid odin/cmd --forbid odin/appshell --forbid odin/webhost --forbid vendor/raven
python -B "$deps" odin/appscreens/instances --require odin/appshell --require odin/instances --require odin/runhost --require odin/appscreens/fence --forbid odin/cmd --forbid odin/webhost --forbid vendor/raven
python -B "$deps" odin/appscreens/settings --require odin/appshell --require odin/webhost --require odin/localconfig --require odin/appscreens/fence --forbid odin/cmd --forbid vendor/raven
python -B "$deps" odin/cmd/noko-app --require odin/appscreens/instances --require odin/appscreens/settings --forbid odin/cmd/noko --forbid vendor/raven
proof=odin/appscreens/fence/proofs/Key.lean
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
.raven/raven quint check odin/appscreens/fence/ask.qnt
odin build odin/appscreens/fence/replay -vet -o:none -out:"$d/ask-replay"
python -B tests/app_instances/gate.py model "$d/ask-replay" "$d/model"
python -B tests/app_shell/check.py source
python -B tests/app_instances/webhost_client_test.py
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in appscreens/fence:6 appscreens/instances:26 appscreens/settings:21; do
    package="${row%:*}"; count="${row#*:}"; label=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$d/$mode/$label.XXXXXXXX")
    python -B tests/app_shell/harness.py first-run "$package" "$count" "$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$label-tests" -keep-executable
  done
  # The four workers client tests of odin/webhost: built once, selected at run time.
  python -B tests/app_instances/webhost_client.py "$d/$mode" "$mode"
  odin build tests/app_instances/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko-app -vet -vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,screenfence,screenprofiles,instances_screen,settings_screen -o:"$mode" -out:"$d/$mode/noko-app"
  python -B tests/app_instances/gate.py run "$d/$mode/driver" "$d/$mode/noko-app" "$check_noko" "$d/$mode/run"
done
python -B tests/app_instances/mutants.py "$d/mutants" "$d/$check_tool"
'''
```

If a merge adds screens, only the `-vet-packages` list grows.

## 12. Gekko gaps and duplicated code

No Gekko primitive is missing for this slice, and nothing here binds Metal or a
framework.

* **Text entry (shell gap, not Gekko).** Gekko has `ime`, but `appshell.Event`
  carries key codes only and no text. Creating a profile and renaming an instance
  need it. The shell slice should offer a one-line field on Gekko's `ime`. Until
  then the screens name the CLI command.
* **Theme (shell gap).** The shell's Light or Dark choice is not stored and a
  screen cannot set it, so "Web console colors" does not change the app.
* **Duplicated between app screens.** `button`, the confirmation bar and the
  note line are private to `runs_screen` and are written again in both screens.
  After the app slices are merged they belong in `odin/appshell`.
* **Duplicated with the CLI.** `visit_stop` repeats `visit_cancel` of
  `odin/cmd/noko/instance_execution_darwin.odin`. That file is being changed by
  the instance slice. After the merge one copy belongs in a package that both use.
* No code duplicated between Emaki and Bukko was seen: Bukko is not in this
  checkout.

## 13. Left open

* `verify:app-instances` and everything it runs: written, but not run in this phase.

* Running, creating, reloading and renaming an instance from the app. Running
  needs the launch grant and code that is private to the CLI.
* Creating a profile, and changing its data folder names. The folder names
  decide where data is; the CLI is the place for that.
* Stores outside the default folder, and `noko instance` without `--store`.
* Showing every worker of several hosts: one HOME has one published host.
* Provider, model and quota settings; device and passkey sign-in (N60).
* Stopping a run that is really in progress is written but only the settled and
  the missing journal are tested here. A literal plan ends at once. After the
  merge with `noko-instance-agents` a held agent run can test it, as `runs` of the
  shell does.

## 14. Implementation steps

Read the safety guide first. After each step run `odin check PACKAGE -vet
-no-entry-point`, and at the end the whole type check. Build and run nothing.

1. `fence`: `fence.odin`, the six tests, `Key.lean`, `ask.qnt`, `replay/main.odin`.
   Trace every witness by hand through the table.
2. `webhost/workers_client_darwin.odin` and its tests. Read `exchange` with
   `strict` first. Keep request building, decoding and the fault table as three
   private procedures without IO.
   `lw.PROFILE_MAX` (64) and `lw.TOKEN_BYTES` (64) are public.
3. `profiles/profiles_darwin.odin`. `Observed` and `Catalog` are large: use
   pointers.
4. `instances/instances.odin` (types, `SCREEN`), `reader.odin`, `store_darwin.odin`.
   Put `// lifetime:` on `home`. Check every `append` and `reserve`: reserve
   `MAX_ROWS` for neither list at open; reserve by the item count before copying.
5. `instances/view.odin`. Take the structure, the confirmation handling and the
   button geometry from `runs/view.odin`: the button at x `right - 16 - 140`, top
   12 in the bar, 140 x 32, the second 8 to its left.
6. `instances_test.odin`: the rig of `runs_test.odin` (`rig_open`, `feed`, `turn`,
   `draw`, `press`) with a fake store.
7. `settings`: the same four files and the tests. Compare parts by pointer, field
   by field for names up to `count`.
8. Two lines and two imports in `odin/cmd/noko-app/screens.odin`: Runs, Instances,
   Settings. Settings stays last when other screens are merged.
9. `tests/app_instances/driver/main.odin` with modes `instances`, `stop`,
   `profiles`, `workers`; one JSON object per line, no judgement.
   `gate.py`, `mutants.py`.
10. The mise task and its entry in `tasks.test`, `ODIN-PACKAGES.md`, the status line
    of this file.
11. Run the type check and the safety check with the base commit. A finding is
    repaired or gets a `// safety:` reason.
12. Write `notes/implementation.md`: files, commands with exit status, every test,
    model, proof and driver part as NOT RUN, differences from this design, and
    what most likely needs attention: the link of `webhost` into `noko-app`, the
    never parsed Lean and Quint sources, `since` before the start of the clock in
    the client, the pixel positions in the flow tests, `noko instance` arguments
    in `gate.py`, and the merge with the changed instance store of N09.
