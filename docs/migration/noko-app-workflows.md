# noko-app-workflows: browse workflows, install packages

Design for slice `noko-app-workflows` (audit item N53), base commit `b0366a8`.
Rust reference: `3c7ee38`, read with `git show`.

Status: implemented and type checked (`odin check -vet`, safety checker). Nothing
is built, linked, tested or proved yet: `mise run verify:app-workflows`, the unit
tests, the Lean proof, the driver and the mutation controls are NOT RUN.

Differences from the design below:

* `Result` has a `serial`, one more for each install asked for. The button says
  "Installing NAME…" until the outcome and a newer result arrived, so a click
  between the two cannot install again.
* `Package` has `offers`, the number of registry entries with its name; the
  subtitle counts with it.
* `VERB_SHOW` for a workflow whose graph has a problem reads it again (the
  retry by click). A graph that cannot be allocated is tried again after
  `RETRY_READS` reads.
* A row that got no key without memory gets one on a later read.
* The texts of an empty or loading list are drawn in the detail area; the list
  is too narrow for them.

## 1. Outcome

The Noko app gets a second screen, **Workflows**, with two tabs. **Workflows**
lists the registered workflows and draws the steps of the selected one on a
canvas with pan, zoom and an overview map. **Packages** lists what is installed
for the user and what the local registries offer, and installs an offer.

### User journey

1. The person opens **Workflows** in the sidebar (or presses Cmd-2). The list
   shows `daily  v3` and `review  v1`, sorted by name.
2. They select `review`. The canvas shows its steps from left to right. They zoom
   out, click in the map and the view jumps there. Below stands
   `Run it with: noko run review`.
3. In a terminal `noko workflow register new.json` adds a workflow. Within about
   a second the list shows it. The selection stays.
4. They open **Packages** and select `app`: version, description, workflows and
   what it needs. They press **Install**. The button turns into "Installing app…".
5. The text says "Installed app 1.0.0 and 1 package it needs." The rows `app` and
   `lib` say `Installed`. `noko package list --scope user` shows the same, and
   `noko package run app --scope user` runs it.
6. A failed install says why, and everything installed before is unchanged.

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| The app has one screen | `odin/cmd/noko-app/screens.odin:9` lists only `runs_screen.SCREEN` |
| The Rust canvas showed no real workflow | `workflow_canvas.rs:1` "Design-only"; `DEMO_NODES` and `DEMO_EDGES` are constants. Nothing in it lists or installs |
| Catalog data exists | `catalog.read` (`odin/catalog/page_darwin.odin`), `catalog.detail_inputs` (`detail_darwin.odin`) |
| The default catalog is opened only by the CLI | `catalog_cli_root` and `catalog_cli_open` are in `package main` (`odin/cmd/noko/default_catalog_darwin.odin`), so they cannot be imported |
| The projected plan has no names | `planhost.View` holds indices only (`odin/planhost/view.odin:16`). Names need the source and `flowplan.step` |
| Plans can contain loops | `odin/flowplan/graph.odin:74`: cycles are forbidden only without an authored `maxIssues`. The layout must handle them |
| Installing exists, offline | `pkgstore_local.run` (`odin/pkgstore/local/verbs_darwin.odin:491`). Its validation service is wired in `package main` (`package_store_darwin.odin`) |
| Search and list exist | `pkgcli.run` with `search` and `list`. Both read all evidence twice, and `list` hashes every installed file, so neither may run once a second |
| A search row does not name its registry | `search_once` (`odin/pkgcli/search_darwin.odin`) emits typed rows without registry and root |
| A name can mean a local folder | `root_candidate` (`verbs_darwin.odin:83`) takes `cwd/NAME` before any registry |

The audit row is right that no screen exists. Installing from GitHub is N22, not
this slice.

## 3. Rust reference: what is kept and what differs

| Rust | Here |
| --- | --- |
| World 1600 x 960, seven demo steps | The world follows from the real plan |
| Node 176 x 64, columns about 270 apart | Node 176 x 64, columns 272 apart, rows 104 apart |
| Pan buttons 120 and 90; zoom 65 to 150 % in steps of 15; Reset | Same. Zoom is a whole percent, so repeated steps do not drift |
| View size guessed as 1120 x 580 | The real canvas size |
| Map 196 x 114, click centres the view, frame at least 8 % | Same. In Rust `w.clamp(0.08, 1.0 - x)` panics when `x > 0.92`; that needs a world 12 times the view, which real plans reach. Here the frame moves left instead |
| Map and controls float over the canvas | They have their own strips. Labels lie above every rectangle, so step names would show through a floating map |
| Bezier edges | Edges of horizontal and vertical pieces (section 13) |
| Edges also in the map | Steps only. 512 edges do not fit the 1024 rectangles of a frame |
| Dot grid | Left out: about 600 rectangles for decoration |
| Rounded cards, shadow, opacity on hover | Flat rectangles, as in the Runs screen |
| Reset to pan (110, 80) | Reset to 100 % and the entry step |
| No scroll | Scrolling over the canvas pans it up and down |

## 4. Structure

```
odin/appscreens/flows/          flows_screen: SCREEN, data, reader, drawing
  flows.odin                    types, limits, SCREEN
  reader.odin                   what to read when; keys; publishing
  packages.odin                 JSON of pkgcli and pkgstore to rows; merge
  graph.odin                    a definition to a Graph (planhost, flowcanvas)
  store_darwin.odin             production Store: catalog, pkgcli, pkgstore
  view.odin                     lists, package pane, input
  canvas_view.odin              canvas, controls, map
odin/appscreens/flows/canvas/   flowcanvas: layout, edges, viewport. Pure
tests/app_workflows/            check.py, mutants.py, driver/
```

`flowcanvas` imports only `core:math`. `flows_screen` imports `appmodel`,
`appservice`, `appshell`, `approot`, `catalog`, `flowplan`, `planhost`, `pkgcli`,
`pkgstore`, `pkgstore/local`, `pkgview` and Gekko's `ui` and `window` through
`vendor/emaki/odin/gekko`. Neither imports `odin/cmd`. `view.odin` and
`canvas_view.odin` do no IO. The five engine packages and `vendor/` are not
edited. `appshell`, `appmodel` and `appservice` need no change.

## 5. Invariants

* **I1 Browsing does not disturb.** The catalog has one exclusive lock
  (`owner_darwin.odin`). It is opened only when `catalog.sqlite` or
  `catalog.authority` changed, on a refresh, for a newly selected workflow, or for
  a limited retry, and closed before anything is parsed. Reading creates no
  folder and no catalog.
* **I2 An idle screen is cheap.** A read without a change is at most six `lstat`
  calls. Package hashing never runs on a timer.
* **I3 What was shown is what is installed.** Install works only for a row with
  state `Offered` and a current nonzero offer token. A token requires a confirmed
  complete search response of 1 through 16 MiB (16,777,216 bytes) inclusive,
  counting framing and every selected row. The worker searches again and refuses if the name is
  not offered exactly once or its version or directory changed. It installs the
  registry, root, directory, kind, name and version that were listed, and never
  looks a new identity up for a click.
* **I4 The registry decides.** The name of a package is never taken as a path.
* **I5 One request of each kind.** The screen has at most one unanswered install
  and one unanswered "show" request.
* **I6 Keys keep their meaning.** A key given to a name never names another one
  while the app runs. Lists may change, the selection stays with its name.
  An offer that stops fitting retires its token. If it fits again it gets a new serial.
* **I7 A failure keeps the data.** If one of the three parts cannot be read, its
  last rows stay with a text above them. The other parts are not affected.
* **I8 Bounded.** 4096 workflows, 2048 packages, 128 steps, 512 edges. A frame
  draws the visible rows, steps and edges. The canvas leaves out edges before it
  runs out of rectangles, and says how many.
* **I9 Safe geometry.** The view stays inside the world, the frame inside the map,
  no two steps overlap, and every edge that is not marked as going back leads to
  a later column.

## 6. Public API

### 6.1 `odin/appscreens/flows/canvas` (package `flowcanvas`)

Contextless, no allocation, `i64` world points.

```odin
MAX_STEPS :: 128
MAX_EDGES :: 512
NODE_W :: 176
NODE_H :: 64
GAP_X  :: 96
GAP_Y  :: 40
MARGIN :: 40
MAX_EXTENT :: i64(1) << 24
MUTANT :: #config(FLOWCANVAS_MUTANT, "")

Edge  :: struct {from, to: u16, back: bool}
Place :: struct {layer, row: u16, x, y: i64}
Size  :: struct {w, h: i64}

// Sets places[i] for each step and back for each edge. False for no steps, more
// than a limit, a short places, or an index out of range; then nothing is used.
layout    :: proc "contextless" (steps, entry: int, edges: []Edge, places: []Place) -> (world: Size, ok: bool)
// The corners of an edge: 4 for a forward edge, 6 for one that goes back.
edge_path :: proc "contextless" (from, to: Place, back: bool, out: ^[6][2]i64) -> int

ZOOM_MIN :: 65
ZOOM_MAX :: 150
ZOOM_STEP :: 15
Viewport :: struct {pan: [2]i64, zoom: i64} // pan in world points, zoom in percent
visible   :: proc "contextless" (view, zoom, world: i64) -> i64 // min(view*100/zoom, world)
pan_by    :: proc "contextless" (v: Viewport, by: [2]i64, view, world: Size) -> Viewport
zoom_by   :: proc "contextless" (v: Viewport, steps: int, view, world: Size) -> Viewport
center_on :: proc "contextless" (v: Viewport, p: [2]i64, view, world: Size) -> Viewport
// The visible part on a map axis of this length, in the units of length.
map_frame :: proc "contextless" (pan, view, zoom, world, length: i64) -> (start, size: i64)
map_point :: proc "contextless" (at, length, world: i64) -> i64 // at limited to 0..length
```

**Layout.**

1. Depth-first search from `entry`, then from every unvisited step in index
   order, following edges in their order. It uses an explicit stack with one edge
   cursor per step, no recursion. Steps are numbered in reverse finishing order
   (`rank`).
2. An edge is `back` when `rank[to] <= rank[from]`. In a depth-first search these
   are exactly the edges to a step that is still on the stack, and self loops.
3. In rank order, each forward edge sets `layer[to] = max(layer[to],
   layer[from] + 1)`. This is the longest path, so a join stands after all its
   inputs.
4. `row` counts the steps of a layer in index order. With `R` the highest row
   count of any layer and `n` that of this layer:
   `x = 40 + 272*layer`, `y = 40 + 52*(R - n) + 104*row`.
5. `world.w = 80 + 176*L + 96*(L-1)`, `world.h = 80 + 64*R + 40*(R-1)`.

**Edges.** Start `(a.x+176, a.y+32)`, end `(b.x, b.y+32)`. Forward: a vertical
piece at `b.x - 48`. Back: right to `a.x+176+24`, down to
`max(a.y, b.y) + 64 + 20`, left to `b.x - 24`, up to the middle of `b`, right into
`b`. An edge that skips a column can pass behind a step; edges are drawn first.

**Viewport.** Every result has `pan` within `[0, world - visible]` per axis and
`zoom` within its limits. `center_on` uses `p - visible/2` before the limit.
`map_frame`: `size = max(visible*length/world, length*8/100)`,
`start = min(pan*length/world, length - size)`. A view or world of 0, below 0 or
over `MAX_EXTENT`, a zoom outside the limits, or a `length` outside `1..2^20`
gives 0 for all results.

### 6.2 `odin/appscreens/flows` (package `flows_screen`)

```odin
MAX_WORKFLOWS :: 4096 // the catalog's own limit
MAX_PACKAGES  :: 2048
RETRY_READS   :: 5    // reads until a failed part is tried again
MUTANT :: #config(FLOWS_SCREEN_MUTANT, "")

// Strings of Data and everything below it live in the snapshot.
Workflow :: struct {key: u64, id: string, sequence: i64}

Package_State :: enum u8 {
	Offered,       // can be installed
	Installed,     // same version offered, or not offered
	Other_Version, // installed, and another version is offered
	Ambiguous,     // offered more than once, or its source is not one identity
	Unsupported,   // not a workflow package
	Unindexed,     // its registry has no index: shown, cannot be installed
}
Package :: struct {
	key:                                     u64,
	offer:                                   u64, // high 32 bits key, low 32 bits serial
	name, title, description:                string,
	offered, installed:                      string, // versions, "" when none
	directory, kind, workflows, needs, tags: string, // lists are joined with ", "
	registry, root:                          string, // unique installable source, or ""
	offers:                                  int,    // entries of this name in the registries
	state:                                   Package_State,
}

Step_Kind :: enum u8 {Text, Pass, Fail, Agent, Reviewer, Command}
Step_Part :: enum u8 {Plain, Worker, Join}
Step  :: struct {name: string, kind: Step_Kind, part: Step_Part, place: flowcanvas.Place}
Graph :: struct {
	key:           u64, // of the workflow; 0: none asked for
	row_sequence:  i64, // the row's sequence when this was read
	sequence:      i64,
	active:        bool,
	problem:       string, // no steps when set
	entry:         int,
	world:         flowcanvas.Size,
	steps:         []Step,
	edges:         []flowcanvas.Edge,
}
Result :: struct {key: u64, code: Act_Code, text: string}

Part  :: enum u8 {Workflows, Installed, Offered}
Note  :: struct {ready: bool, problem: string} // ready: read at least once
Data  :: struct {
	notes:         [Part]Note,
	workflows:     []Workflow, // by id
	packages:      []Package,  // by name
	more_packages: bool,       // over MAX_PACKAGES
	graph:         Graph,
	result:        Result,     // of the last install
}

VERB_SHOW    :: u8(1)
VERB_INSTALL :: u8(2)
Act_Code :: enum u8 {Done, Gone, Changed, Failed, Unknown}

SCREEN :: appshell.Screen{...} // title "Workflows", id "flows", 1000 ms visible, 30000 ms hidden, no menu

// The effects of the reader. All run on the worker. Text and bytes are allocated
// with a, a scratch arena. problem "" is success.
Found      :: struct {id: string, sequence: i64}
Definition :: struct {bytes: []u8, sequence: i64, active: bool}
Listing    :: enum u8 {Installed, Offered}
Stamp      :: [2]File_Stamp // device, inode, size, seconds, nanoseconds; zero when absent
Store :: struct {
	user:       rawptr,
	stamp:      proc(user: rawptr, part: Part) -> Stamp,
	workflows:  proc(user: rawptr, a: mem.Allocator) -> ([]Found, string),
	definition: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string),
	packages:   proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (json: string, problem: string),
	offered:    proc(user: rawptr, a: mem.Allocator) -> (rows: []pkgcli.Listed_Offer, problem: string),
	install:    proc(user: rawptr, offer: pkgcli.Offer, a: mem.Allocator) -> (json, warning, problem: string, unknown: bool),
}

reader_open  :: proc(store: Store, a: mem.Allocator) -> (^Reader, bool)
reader_read  :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status
reader_act   :: proc(r: ^Reader, action: appmodel.Action) -> u8
reader_close :: proc(r: ^Reader)
```

### 6.3 Reader

Each of the three parts has: the rows of its last good read, its stamp, `stale`,
`retry_in`, `Note`. Rows of one read live in one heap allocated `Bundle` with its
own `virtual.Arena`; a new bundle replaces the old one only when complete.
`packages` is a fourth bundle, merged from the two package parts with cloned
strings. The graph has its own bundle too.

**Keys.** `map[string]u64` with owned names, `w:` or `p:` in front, from 1 up. For
a new name: clone, `reserve` one more entry and check the error, then insert. At
65536 names or without memory a row gets key 0: it is shown and cannot be
selected.

**Read.**

1. `free_all` the scratch arena. `full` marks all parts and the graph stale.
2. Take the stamp of each part. A changed stamp marks the part stale. A failed
   part counts `retry_in` down and is stale at 0. The graph is stale when the
   wanted key has no graph, or the row's `sequence` differs from
   `graph.row_sequence`.
3. Work off the first stale item in the order Workflows, graph, Installed,
   Offered. The stamp stored is the one taken before the read. If the work
   changed something to show, stop here; otherwise go on with the next. Look at
   `stop` before each item and return `Unchanged` when it is set. A failure sets
   `retry_in = RETRY_READS` and keeps the rows. The same failure again is no change.
4. Publish when something changed since the last publication: copy rows, strings
   and graph into the draft. `More` while an item is stale, else `Published`.
   Without a change return `Unchanged`. No memory for the draft: `Failed` with
   "Not enough memory.", and the change stays to be published.

So the first read shows workflows at once and the slow package listings follow in
their own reads. The other screens get their turn between them.

**`VERB_SHOW`** (key of a workflow): keep it as the wanted key, `Done`; `Gone` if
no row has it. The hub reads this section right after an action. If the wanted
workflow leaves the list, drop the wanted key and the graph.

**`VERB_INSTALL`** (offer token of a package):

1. No such row, or state not `Offered`: `Gone`, "This package is not offered any
   more."
2. A zero or stale row token, or a confirmed search response that does not fit,
   returns `Changed` before any store call. Read `packages(.Offered)` again and count the rows with this name. Unless there
   is exactly one, of kind `workflow`, with the same version and directory:
   `Changed`, "The registry changed. Look at it again before you install."
3. `install(offer)` with the registry, root, directory, kind, name and version
   of the row. `offered` is not called for a click. On a problem `Failed` with that text. Otherwise `Done` with
   "Installed NAME VERSION.", taking the version from the entry with this name in
   the report. With N more entries: "Installed NAME VERSION and N packages it
   needs." (1: "1 package"). A warning is added after a space. After a commit
   nothing is refused for memory: the report is moved, not copied, and a warning
   that cannot be copied is "store committed; database not synced". A result
   that does not fit its 800 bytes is not cut: it is "Installed." and the
   warning. The pane shows the result under the selected name also after its row
   left the list. `result.warning_at` says where the warning starts in the text,
   0 without one, and the pane draws it on a line of its own, so that a long
   sentence cannot push it behind the ellipsis.
   A command that fails with neither output nor error text is `Unknown`, "It is
   not known whether the package was installed. Check the installed packages
   before you try again.": pkgstore_local answers so when it cannot copy its
   reply, which also happens after the commit. It is never asked again by itself.
4. In every case mark Installed and Offered stale and publish `result`.
   `result.relisted` becomes true once both listings were tried again, whether
   they changed, stayed the same or failed, and that is published even when no
   row changed. Changed Installed rows are still published before Offered is
   read.

A small window remains between steps 2 and 3. The text then names the version that
was really installed.

**Offered rows.** A read of the Offered part calls `offered` once: every row
comes with the source and choice of the same confirmed reading, so the texts of
one root are never joined with the source of another. The reader passes its own
allocator, copies the rows into the bundle and releases them once with
`pkgcli.listing_destroy`, also when the rows did not change or a copy failed. No
registry is an empty list; a read or memory failure keeps the old rows and is
tried again. Only a name with one entry whose choice is `Installable` shows a
source and may be installed. An oversized confirmed response keeps the rows
browsable and clears all offer tokens. Zero forbids installation, including when
the response cannot fit or serials are exhausted. One entry that is `Browse_Only` is `Unindexed`, one
that is `Ambiguous` is `Ambiguous`. A change of registry or root, or of a
displayed title, description, workflow list or tags, gives the row a new offer
serial, so an older click is `Changed`. The reread of a click compares those
texts too, cut as they are shown, without keeping anything.

**Definition to graph** (`graph.odin`): `planhost.open_inputs(bytes, {},
planhost.definition_caps(), scratch)`, `defer flowplan.release`, then
`planhost.project`, `flowplan.step` and `flowplan.node` for names and kinds, and
`flowcanvas.layout`. `View` allows 512 edges, as `flowcanvas` does. Role
`Reviewer` gives kind `Reviewer`. This runs after the catalog is closed.

**Package JSON** (`packages.odin`, `core:encoding/json`, scratch arena, at most
16 MiB):

* `list`: `packages[]` with `name`, `version`, `dependencies[]`. Both listings may
  also be the empty form with `"packages":[]`.
* `search`, read again for a click only: `packages[]` with `name`, `directory`,
  `kind`, and optional `version`, `title`, `description`, `workflowIds[]`,
  `tags[]`. The rows of the list come typed from `offered`.
* Anything of another type makes the part fail with "The package list cannot be
  read." A `description` or joined list is cut at 480 bytes on a character
  boundary.

Merge by name; both inputs are sorted by name. More than one offer for a name:
`Ambiguous`, or the installed state if installed, and no source is shown. Not a workflow and not
installed: `Unsupported`. `needs` comes from `dependencies` of the installed row;
a search row gives no names of dependencies.

### 6.4 Production store

`Native` is owned by the source state: `home` borrowed from `Env`; `real`, the
`realpath` of HOME, and `db`, the package database path, both owned.

* **Stamps** (`lstat`): Workflows: `catalog.sqlite` in `.Catalog_Store` and
  `catalog.authority` in `.Catalog_Config`, by `approot.locate`. Installed:
  `~/.noko/noko-lock.json`, `~/.noko/riela-lock.json`. Offered: `registries.json`
  below `~/.noko/workflow-packages` and `~/.riela/workflow-packages`. A new
  package inside a registry folder is seen after **Refresh** (Cmd-R); the
  subtitle of the tab says so.
* **Catalog root**: `approot.open_explained(home, area, false)` for both folders,
  `fstat` both, build `catalog.Verified_Root`. `Absent`, or neither file present,
  means no workflows and no problem. Otherwise `catalog.open(root, .Existing, a)`.
  Do not wait on `Busy`. Always the default catalog, as the Runs screen uses the
  default run store.
* **`workflows`**: pages of 100 with `catalog.read(.List)`, following `next` while
  `count == 100` and `next.id_len > 0`, at most 41 pages. Copy ids. Caller
  `{principal = "local", read = true}`. Close the owner, then both descriptors,
  on every path.
* **`definition`**: `catalog.detail_inputs(owner, {principal = "local", read =
  true, source = true}, id, {}, true, {}, a)`. Return the bytes, sequence and
  `active`; close before returning.
* **`packages`**: `pkgcli.run({"list", "--scope", "user", "--output", "json"},
  real, real, a)`, or `search` with `"--limit", "2049"`. Exit 1 with "no local
  registry roots found" is no problem and gives an empty list.
* **`offered`**: `pkgcli.find_listing({user_scope = true}, real, real, a, 2049)`:
  the rows of the search, each with the identity of the root it was read from,
  from one sample that a second reading confirmed. `.Missing` is an empty list,
  `.Unreadable` "The package list cannot be read.". It selects with the search's
  own steps. Only an `Installable` row carries registry and root; `Ambiguous`
  means another identity shows alike, also past the limit; `Browse_Only` comes
  from a root without `registry-index.json`, which `discover` skips. Where an
  indexed and an indexless root hold the same registry, name and directory, the
  search shows the indexed row. A listing of 2049 rows omits its last name.
* **`install`**: `pkgstore_local.install_observed` with the listed offer, `{verb =
  .Install, target = offer.name, scope = "user", json = true}` and `Env{cwd = "/dev/null/noko-app", home = real,
  db_path = db}`. **The working folder must not exist**: `root_candidate` looks
  for `cwd/NAME` before the registries, so with HOME as `cwd` a folder `~/app`
  would be installed instead of the offer. `/dev/null` is never a folder, so
  nothing can appear there. Other `Env.cwd` uses concern the project scope or
  options that are not set.
  A root that no longer gives that identity is refused with "package offer
  changed since it was shown" and nothing changes.
* **Services**: `snapshot` is `pkgcli.snapshot` with the version check of
  `validate`, so admission uses one sample; `verified` is `pkgcli.verified_scope`.
  `validate` runs `pkgcli.run({"validate", path, "--output",
  "json"}, real, real)` and parses `name`, `version`, `digest`, as
  `package_validate_service` does. `verify_scope` runs `pkgcli.run({"list",
  "--scope", scope}, real, real)`, as `package_verify_service` does
  (`package_store_darwin.odin:174`): `""` on exit 0, else the error text without
  `package: ` and the newline. It must be real: every install calls it. `install`
  ends in `sync_after`, and `sync_scope` (`sync_darwin.odin:93`) asks it before it
  writes `noko.db`. A refusal there leaves the package installed but the database
  behind, and `noko package run` then refuses it. On a non-zero exit with an empty
  error text (`pkgcli.run` without memory) both services return "package
  verification failed", because an empty string means accepted.
  Returned strings are cloned with the `context.allocator` of the call, which is
  the arena of `pkgstore_local.run`, before the `pkgcli` outcome is destroyed.
  `ctx` points to `Native`, which outlives the call.
* **Database path**: `package_database_path` of the CLI: `NOKO_DB_PATH` if set and
  absolute, with its parent resolved; else `real/.noko/noko.db`.
* `pkgcli` and `pkgstore_local` set their own allocators. For the catalog calls
  set `context.allocator` to `a`, as the Runs reader does.

| Source | Text |
| --- | --- |
| `Busy` | The workflow catalog is in use by another noko command. |
| `approot` refusal | The workflow catalog cannot be used: PART CAUSE. |
| other catalog error, list | The workflow catalog cannot be read. |
| `detail`: `Missing` | This workflow is no longer registered. |
| `detail`: `Invalid_Input`, `Unauthorized`, `Conflict`, `Unsupported` | The steps need inputs or permissions. See: noko workflow show ID |
| `detail`: other; plan not accepted | The steps of this workflow cannot be read. |
| no HOME | HOME is not set. |
| `pkgcli`, `pkgstore` | their own text without `package: ` and the newline, cut at 300 bytes |

### 6.5 Drawing and input

Window 1380 x 840, area x 200 to 1380. All sizes are clamped at 0, so a small
window draws less and never fails.

| Part | Place |
| --- | --- |
| Title "Workflows", subtitle | baselines 30 and 50, x 224 |
| Tabs Workflows, Packages | y 16 to 48; x 1116 to 1236 and 1244 to 1364 |
| List | x 200 to 520, y 64 to 840, rows of 44. A problem takes y 64 to 96 first |
| Line | x 520, 1 wide |
| Detail | x 521 to 1380 |
| Name, facts | baselines 86 and 104, x 537 |
| Controls | y 118 to 146: ← ↑ ↓ → − (32 wide, every 36 from x 537), percent text (52), +, Reset (64), Hide map or Show map (88) |
| Canvas | x 521 to 1380; y 152 to 682, or to 812 without the map |
| Map strip | y 682 to 812; map x 1168 to 1364, y 690 to 804; text at x 537 |
| Foot | baseline 831: how to run it |

* Subtitles: "N workflows"; "N installed, M offered. Cmd-R looks for new
  packages." With `more_packages`: "Showing N packages. The list is incomplete."
  and, with no row, "The list is incomplete: a registry offers more than one
  search returns."
* Facts: "Version 3, 7 steps". Foot: "Run it with: noko run ID", or for an
  inactive one "Switched off. Switch it on with: noko workflow activate ID".
* Empty lists: "No workflows yet. Add one with: noko workflow register FILE" and
  "No packages. Check your local user registries, then press Cmd-R to refresh.".
  Before the first
  read: "Loading…". Nothing selected: "Select a workflow to see its steps."
* Step: a `surface` rectangle, a 4 wide bar in the kind's colour (Agent `sky`,
  Reviewer and Command `amber`, Fail `coral`, others `emerald`), the name in
  `Body` and the kind in `Small`, with " · start", " · worker" or " · join".
  Kinds read Text, Pass on, Stop with an error, Agent, Reviewer, Command. Text
  keeps its size at every zoom, as in Rust.
* Edges are `ink_muted`, edges that go back `amber`, each piece
  `max(1.8*zoom/100, 1.2)` thick.
* Order: list, header and controls, then edges, steps, map. Before the edges:
  `room = MAX_QUADS - f.quads - 2*visible steps - (steps + 8)`. An edge whose box
  meets the view is drawn if its 3 or 5 pieces fit into `room`, else counted. The
  map strip then says "N connections are not drawn."
* Map: a `subtle` ground, one mark per step of at least 6 x 4, and the frame as
  four 2 point lines.
* Package pane from y 86, lines 24 apart: name, title, description, versions,
  workflows, needs, tags; empty ones are left out. The place under them holds
  **Install** (140 x 32) for `Offered`, "Installing NAME…" while it runs, or a
  sentence: `Installed`: "Run it with: noko package run NAME --scope user";
  `Other_Version`: "An update follows the installed source, which may differ:
  noko package update NAME --scope user";
  `Ambiguous`: "More than one entry has this name." and below it "Only if a
  registry has one such entry: noko package install NAME --registry ID --scope
  user"; `Unsupported`: "This screen installs only workflow packages.";
  `Unindexed`, listed as "Browse only": "Browse only: its registry has no
  registry-index.json."
  While the result of the last install of a row is a success with a warning,
  that row gets neither the run nor the update sentence.
  **Install** is drawn only whole: a window that cuts the button or its title
  has no target. While an install is unanswered no other row has the button and
  says "Wait for the current install to finish."
  Under it stands `data.result.text` when its key is this package; `coral` unless
  `Done`, and the warning line always `coral`. The result of the package being
  installed is not shown while its serial is not newer than the one at the post.
* The last line of the pane is "Registry: ID, ROOT" of the listed offer, below the
  result, so that it moves no button.

Target kinds: 1 workflow row, 2 package row, 3 tab, 4 control, 5 map, 6 install.
A row with key 0 is drawn without a target. The key of 6 is the package key; a
click counts only if it is still the selected one.

State of the screen: tab, two `List`s, two selected keys, `Viewport`, whether the
map is shown, the key the viewport belongs to, `show {ticket, key}`,
`install {ticket, key}`, `full` (the hub refused).

* **Show**: `want_graph` posts `VERB_SHOW` when a workflow is selected, no show is
  unanswered, the graph has another key and `show.key` is not the selected one.
  Call it after a selection, `Data` and `Outcome`. An answered show clears only
  the ticket, so a failing workflow is not asked for in a loop. Fast arrow keys
  therefore leave one request running and then ask for the last selection. A
  click on the selected row clears `show.key` first, which is a retry.
* **Install**: post on click when none is unanswered, the Packages tab is chosen
  and what was built is on screen: the target of an earlier frame posts nothing.
  Outcome with that ticket ends it. A refused post says "Too many requests are
  waiting. Try again." and keeps the result shown before.
* **Data**: a graph with a new key sets the viewport to 100 % and centres the
  entry step. The same key with a new world only limits it again.
* **Keys**: Up and Down step the list of the tab. Return never installs.
* **Scroll**: over the list `list_scroll`; over the canvas pan by
  `-dy*100/zoom`, or 40 per line when not precise. Values that are not finite do
  nothing; the size is limited to 1e6.
* `Hidden` and `Open_Key` change nothing. There is no menu row.

No confirmation is asked: installing copies files into `~/.noko/packages`, starts
nothing, replaces nothing, and `noko package remove` undoes it.

## 7. Ownership and failure paths

| Object | Owner | Released |
| --- | --- | --- |
| `Reader`, scratch arena, key names | source state, worker | `reader_close` |
| `Bundle` | the reader; heap allocated because its arena must not move | when replaced, `reader_close` |
| `Native.real`, `Native.db` | source state | `source_close` |
| Catalog owner, two descriptors | one store call | before it returns |
| Catalog that refused to close, and what its failed read was told | `Native` | when the owner closes or becomes terminal |
| `Data` | the draft arena | by the hub |
| `pkgcli` and `pkgstore` outcomes | the store call | cloned to scratch, then `outcome_destroy` |

* A failed bundle is destroyed and the old one stays (I7).
* `catalog.close` can fail and then keeps its descriptors. Report the part as
  failed. When the read had failed too, both sentences are told, the first cut so
  that the second stays whole within the 310 bytes of a problem; without memory
  for that, the one about closing. While the owner is held as busy, a retry of
  the same read (list, steps or switch, and the same workflow) is told the same
  two sentences; any other read is told the one about closing. `Native` keeps a
  copy in fixed buffers, so it survives the reader's scratch reset, and forgets
  it when the owner closes or cannot be tried again.
* Quitting during an install: `shutdown` waits 3 seconds, then the process ends.
  The long part, copying and checking, only touches staging folders. The step
  that changes the store is short, but if the process ends inside it the store
  says "package store has an interrupted transaction", exactly as for a CLI that
  is killed there. Repair is open in the package store (section 14).
* There is one worker. During an install the Runs list stands still and a cancel
  waits. Local packages take well under a second.
* While the app reads the catalog, a CLI command on the default catalog waits up
  to 10 seconds (`DEFAULT_CATALOG_WAIT`); a read takes milliseconds. A command
  that names the default folders explicitly does not wait and can see `Busy`.

## 8. Files

New: the files of section 4, `flows_test.odin`, `canvas/canvas_test.odin`,
`canvas/proofs/Canvas.lean`.

Changed: `odin/cmd/noko-app/screens.odin` (an import and one line after
`runs_screen.SCREEN`), `mise.toml` (one task, one entry in `tasks.test`),
`ODIN-PACKAGES.md` (three lines in "Noko app"), this file.

## 9. Lean and Quint

**`Canvas.lean`** (core Lean, no `sorry`, no axiom), over `Nat`:

```lean
def visible (view zoom world : Nat) : Nat := min (view * 100 / zoom) world
def clampPan (p view zoom world : Nat) : Nat := min p (world - visible view zoom world)
def frameSize (vis world len : Nat) : Nat := max (vis * len / world) (len * 8 / 100)
def frameStart (pan vis world len : Nat) : Nat :=
  min (pan * len / world) (len - frameSize vis world len)
def nodeX (layer : Nat) : Nat := 40 + 272 * layer
def nodeY (most rows row : Nat) : Nat := 40 + 52 * (most - rows) + 104 * row

theorem pan_inside (p view zoom world : Nat) :
    clampPan p view zoom world + visible view zoom world ≤ world := by
  unfold clampPan visible
  omega

theorem frame_inside (pan vis world len : Nat) (h : vis ≤ world) :
    frameStart pan vis world len + frameSize vis world len ≤ len := by
  have h1 : vis * len / world ≤ len := Nat.div_le_of_le_mul (Nat.mul_le_mul_right len h)
  have h2 : frameSize vis world len ≤ len := by
    unfold frameSize
    omega
  have h3 : frameStart pan vis world len ≤ len - frameSize vis world len := by
    unfold frameStart
    exact Nat.min_le_right _ _
  omega

theorem columns_apart (a b : Nat) (h : a < b) : nodeX a + 176 + 96 ≤ nodeX b := by
  unfold nodeX
  omega

theorem rows_apart (most rows a b : Nat) (h : a < b) :
    nodeY most rows a + 64 + 40 ≤ nodeY most rows b := by
  unfold nodeY
  omega

theorem node_in_world (layer layers most rows row : Nat)
    (h1 : layer < layers) (h2 : row < rows) (h3 : rows ≤ most) :
    nodeX layer + 176 + 40 ≤ 80 + 176 * layers + 96 * (layers - 1) ∧
    nodeY most rows row + 64 + 40 ≤ 80 + 64 * most + 40 * (most - 1) := by
  unfold nodeX nodeY
  omega
```

The Odin code clamps negative pans to 0 before this. That products fit is plain:
`2^24 * 2^20 < 2^63`. The layer rule is tested against all small graphs.

**No Quint model.** The hub already guarantees one outcome per accepted action
(`odin/appmodel/feed.qnt`). What this screen adds is two independent
"one unanswered request" slots and one comparison before an install. Tests 9 to 12
below cover every transition of them.

## 10. Acceptance tests

Expected values come from this document. The text rule of
`tests/app_shell/check.py source` also covers these files: they must not contain
a model or vendor name such as `claude-` or `opus`, not even in test data.

**`flowcanvas`, 10 tests**

1. `longest_path`: edges 0-2, 0-1, 1-2 give layers 0, 1, 2, none back.
2. `layers_match_scan`: all 64 graphs on 4 steps with edges from lower to higher
   index. Expected: a recursive longest path over predecessors, written in the
   test. No edge is back.
3. `loops_go_back`: all 512 graphs on 3 steps with any of the 9 edges. Every
   forward edge goes to a higher layer; every back edge `u-v` has a path `v` to
   `u` in the full graph (reachability by repeated union in the test); a graph
   without a cycle has none.
4. `demo_positions`: the graph of the Rust demo, 7 steps, 8 edges. World
   1344 x 352. x is 40, 312, 584, 584, 584, 856, 1128; y is 144, 144, 40, 144,
   248, 144, 144.
5. `boxes_apart`: for 200 graphs from a fixed seed, no two boxes meet, and each is
   at least 40 inside the world.
6. `edge_paths`: demo edge 1-2 is (488,176) (536,176) (536,72) (584,72). The back
   edge of 0-1, 1-0 (boxes at (312,40) and (40,40)) is (488,72) (512,72) (512,124)
   (16,124) (16,72) (40,72).
7. `zoom_steps`: from 100 down four times 85, 70, 65, 65, then up seven times 80,
   95, 110, 125, 140, 150, 150.
8. `pan_and_jump`: view 859 x 530 in the demo world. Right by 120 five times: 120,
   240, 360, 480, 485; down stays 0. At 65 % the limit is 23, at 150 % 772. Centre
   on (672, 176) gives (243, 0).
9. `map_frame_values`: length 12544. World 1344, view 800: pan 544 gives (5077,
   7466), pan 0 (0, 7466). World 34800, view 800: pan 34000 gives (11541, 1003),
   pan 17000 (6127, 1003).
10. `refuses`: 0 and 129 steps, 513 edges, an index out of range, view 0, world 0,
    zoom 64, length 0.

**`flows_screen`, 15 tests**, with a fake `Store` that counts calls and returns
literal JSON and literal definitions

1. `first_read_in_parts`: three reads give `More`, `More`, `Published`; the notes
   become ready one by one; one call for each part.
2. `unchanged_costs_nothing`: 10 more reads: `Unchanged`, no further call.
3. `stamp_reads_one_part`: a changed Installed stamp calls only the list.
4. `failure_keeps_rows`: a failing part keeps its rows with the text; the next
   call comes with the fifth read after it, not before; the same failure is
   `Unchanged`; success clears the text.
5. `keys_survive`: `b, d`, then `a, b, c, d`, then `d`: `b` and `d` keep their
   keys, `a` and `c` get new ones, and `b` coming back has its old key.
6. `merge_states`: one row for each `Package_State`, and an installed one that is
   offered twice.
7. `graph_of_selected`: a fan-out definition with steps `start`, `each`, `end`:
   layers 0, 1, 2, parts plain, worker, join, two edges. A new `sequence` in the
   list reads it again, an unchanged one does not.
8. `graph_refused`: a store problem gives a graph with that key, the text and no
   steps, and is not read again until its row changes or a full read.
9. `install_outcomes`: report with one and two packages, a warning, a problem;
   exact texts. Afterwards the list is read again.
10. `install_checks_offer`: with another version, another directory, two offers
    or none in the second search the code is `Changed` and `install` was called 0
    times. A row that is not `Offered` gives `Gone`.
11. `one_show_at_a_time`: three selections before an outcome post one action; the
    outcome posts one more, for the last selection.
12. `install_by_click`: two clicks on Install post one action, and the pane says
    "Installing app…"; after outcome and data it shows the result. Return on a
    selected offer posts nothing.
13. `canvas_controls`: clicks on →, −, Reset, the map and Hide map with the values
    of `flowcanvas` test 8, and the canvas height 530 and 660.
14. `edge_budget`: 5 layers of 9 steps, all 324 edges between neighbours, at 65 %.
    Nothing is dropped by the frame, at most 1024 rectangles, more than 0
    connections reported, and every step in view has its label.
15. `allocation_failures`: fail at the first, second and each later allocation of
    open, read and act: no leak, no crash, and a later read succeeds.

**`tests/app_workflows/check.py`**

* `source`: `view.odin` and `canvas_view.odin` import none of `catalog`, `pkgcli`,
  `pkgstore`, `core:os`, `core:sys/posix`, `approot`.
* `pixels`: the driver captures 1380 x 840 at scale 1 and 2, light and dark, with
  4096 workflows and the demo graph. 18 row targets (776 / 44 = 17.6), the same
  number of commands with 100 workflows. The middle of the bar of step 1 at 100 %
  has the colour `sky`. No ink of a step name inside the map strip (y 682 to 812)
  apart from x 1168 to 1364 and its text. The Packages tab with 2048 packages
  draws 18 rows. Each capture says how many workflows its model held, 100 or
  4096, before the two costs are compared, and the Packages capture that its model
  held all 2048 packages.
* `real`: a private HOME, the real `noko`, no window.
  1. Without `~/.noko` the driver reports empty lists and creates nothing.
  2. `noko workflow register` adds `daily` (one step) and `wave` (a fan-out).
     `registries.json` names a registry folder with `app` 1.0.0, which needs
     `lib`; build both with `package()` of `tests/package_store/cli.py`.
     `HOME/app` is a decoy package `app` 9.9.9.
  3. The driver, with the real store, hub and supervisor, prints the workflows,
     shows `wave` and prints its layers, prints the packages, installs `app`,
     waits until both listings were tried again and prints result and packages.
  4. Expected: `daily`, `wave`; layers 0, 1, 2; `app` and `lib` offered; "Installed
     app 1.0.0 and 1 package it needs."; both installed.
  5. A separate `noko package list --scope user` prints `app 1.0.0` and
     `lib 1.0.0`, and `noko package run app --scope user` exits 0, without a
     `noko package sync` before it: the install itself updated `noko.db`. In a
     second HOME
     `noko package install app --scope user` gives the same lock entries. Each of
     the two holds exactly `app` and `lib` with the version, registry, folder,
     digest and dependencies of the fixture, kind `workflow`, no plugins and the
     digest algorithm and format.
  6. The catalog files, including their times, are unchanged by the driver.
  7. With `lib` removed from the registry of a third HOME that already has another
     package: "missing dependency: lib", and store and lockfile are byte for byte
     the same.
  8. In a fourth HOME another package is installed and one of its files changed
     afterwards. Installing `app` gives `Done` with "Installed app 1.0.0 and 1
     package it needs. store committed; database not synced: package digest
     mismatch", and `noko package run app --scope user` refuses with exit 1, no
     output and exactly the `noko package sync` hint. The Installed part
     then reports "package digest mismatch" too. So the check of
     the scope is not a stub that always accepts.
* `busy`: Python holds `flock` on `catalog.lock`; the driver reports the busy text
  and shows the rows after the lock is gone.
* The driver reports the graph of `wave` only when the shown graph has the key and
  the version of the `wave` row. `records` feeds it another workflow's graph with
  the same layers, a stale version and the asked one.
* `session`, and the HOME rule that replaces "below its scratch folder": the shared
  controls of `noko-app-shell.md`, section 10.

**Mutation controls** (`mutants.py`): each fails exactly the named tests, with a
clean run before and after.

| Define | Defect | Must fail |
| --- | --- | --- |
| `FLOWCANVAS_MUTANT=first_layer` | the first input decides the layer | `longest_path`, `layers_match_scan`, `loops_go_back` |
| `FLOWCANVAS_MUTANT=frame_free` | the map frame is not moved left | `map_frame_values` |
| `FLOWS_SCREEN_MUTANT=reread` | stamps are ignored, every part is read again | `first_read_in_parts`, `unchanged_costs_nothing`, `stamp_reads_one_part`, `failure_keeps_rows`, `probe_errors_keep_rows` |
| `FLOWS_SCREEN_MUTANT=blind_install` | no second search | `install_checks_offer` |

Trace each mutant by hand while writing. If it must fail another test too, correct
this table and the test, and say so in the notes.

## 11. mise task

Add `"verify:app-workflows"` at the end of the `depends` list of `[tasks.test]`
and this at the end of `mise.toml`:

```toml
[tasks."verify:app-workflows"]
description = "Verify the Workflows screen of the Noko app: package boundaries, Lean canvas geometry, unit tests, offscreen pixels, real catalog browsing and package installation under a private HOME, and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/appscreens/flows/canvas --forbid vendor --forbid odin/appshell --forbid odin/catalog --forbid odin/pkgstore
python -B "$deps" odin/appscreens/flows --require odin/appshell --require odin/appscreens/flows/canvas --require odin/catalog --require odin/pkgcli --require odin/pkgstore/local --forbid odin/cmd --forbid odin/appscreens/runs --forbid vendor/raven
python -B "$deps" odin/cmd/noko-app --require odin/appscreens/flows --forbid odin/cmd/noko --forbid vendor/raven
proof=odin/appscreens/flows/canvas/proofs/Canvas.lean
if grep -nwE 'sorry|admit|native_decide|unsafe|partial|^axiom' "$proof"; then echo "proof hole or new axiom"; exit 1; fi
.raven/raven lean prove "$proof"
python -B tests/app_workflows/check.py source
for mode in $check_modes; do
  mkdir "$d/$mode"
  for row in appscreens/flows/canvas:10 appscreens/flows:30; do
    package="${row%:*}"; count="${row#*:}"; label=$(echo "$package" | tr / -)
    fixture=$(mktemp -d "$d/$mode/$label.XXXXXXXX")
    python -B tests/app_shell/harness.py first-run "$package" "$count" "$fixture" odin test "$root/odin/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$label-tests" -keep-executable
  done
  odin build tests/app_workflows/driver -vet -o:"$mode" -out:"$d/$mode/driver"
  odin build odin/cmd/noko-app -vet -vet-packages:main,flows_screen,flowcanvas -o:"$mode" -out:"$d/$mode/noko-app"
  python -B tests/app_workflows/check.py run "$d/$mode/driver" "$d/$mode/noko-app" "$check_noko" "$d/$mode/run"
done
python -B tests/app_workflows/mutants.py "$d/mutants" "$d/$check_tool"
'''
```

`check.py run` uses the app binary only for `--help`: exit 0 and nothing created.

## 12. Merge notes

Other app slices also add a line to `screens.odin`, to `tasks.test` and to
`ODIN-PACKAGES.md`. Keep all of them. Do not touch `verify:app-shell`. The number
of the Cmd key follows from the order of the list. N22 may add network sources to
`pkgstore_local.run`: an install may then take long on the one worker, so that
merge must look at the wait at quit and at cancelling runs.

## 13. Gekko gaps

| Missing | Needed API | Until then |
| --- | --- | --- |
| Curves in a scene | `ui.add_curve(w, from, c1, c2, to, width, scale, color)`, one item per curve. `ui.add_segment` emits a rectangle per pixel column, so one edge would use up a frame | Horizontal and vertical pieces |
| Layers of rectangles and text | Layers in `scene_paint.Scene` (named by the shell slice too) | Map and controls in their own strips |
| Rounded rectangles and shadow in a scene | `ui.add_decoration` with radius and shadow | Flat rectangles |
| Repeated pattern | One quad with a dot pattern | No dot grid |

The shell, not Gekko, lacks two things: `appshell.Event` carries neither `dx` of a
scroll nor a drag, so there is no sideways scroll and no dragging of the canvas;
and it has no text field for a screen, though Gekko has `text_field`.

Seen twice: `emaki/odin/diagram` has a camera and `diagram_view` a renderer. They
are built for an own render pass and not for the shell's scene. Bukko is not in
this checkout and was not compared. In Noko, opening the default catalog and the
package services now exist in `odin/cmd/noko` and in `store_darwin.odin`. Move
them into packages when no other slice edits those files.

## 14. Left open

* Adding a workflow file from the app. Gekko has `dialogs.open_file`; it needs a
  hook in `appshell.Desk` and an action that can carry a path. Until then the
  empty list names the command.
* Update and removal of packages, switching workflows on or off, older versions,
  search. The commands exist and the texts name some of them.
* The steps of a package before installation: `pkgcli search` does not say where
  its rows come from.
* Workflows that need inputs are listed but not drawn.
* Repairing a package store with an interrupted transaction. No command does it.
* Packages from GitHub (N22). Catalogs and stores named by environment variables.
* VoiceOver, as in the shell slice.

## 15. Instructions for the implementer

Read `.agents/odin-safety/GUIDE.md` and `odin/appscreens/runs` first; follow its
form. Check each package with `odin check <package> -vet -no-entry-point`. Build
and run nothing in this phase.

1. `odin/appscreens/flows/canvas`: `layout.odin` and `viewport.odin` as in 6.1, the
   two mutants with `when MUTANT == ...`, 10 tests, `Canvas.lean` as in section 9.
   Check every argument before the first arithmetic.
2. `flows.odin`: the types, limits and `SCREEN`.
3. `packages.odin`: JSON to rows, the merge, the result text. Every type assertion
   uses the two-value form.
4. `graph.odin`. Release the plan on every path. Copy names; they borrow the plan.
5. `reader.odin`: bundles, keys, `reader_read`, `reader_act`. Put `// lifetime:`
   on each borrowed pointer. Build a bundle completely before it replaces the old
   one. No `defer` frees or assigns a named result.
6. `store_darwin.odin` as in 6.4. Write the comment about `/dev/null/noko-app` next
   to it. Wire both services to `pkgcli`; a stub for `verify_scope` breaks every
   install. Close descriptors on every path, and never the owner twice.
7. `view.odin`, then `canvas_view.odin`. Take all places from one
   `Areas` struct that both drawing and input compute with the same procedure.
8. `flows_test.odin`: 15 tests. Copy the `Rig` of `runs_test.odin`. Compute each
   click position from the table in 6.5, not from the code.
9. `screens.odin`: the import and the line.
10. `tests/app_workflows`: driver modes `pixels` and `real`, one JSON object per
    line, refusing a HOME that is not below its scratch folder; `check.py` and
    `mutants.py` in the form of `tests/app_shell`. The URL of a registry row must
    be a GitHub URL (`odin/pkgregistry/registry.odin:58`); it is never opened.
    HOME, `.noko` and everything below must have mode 0700. No text may contain
    the path of the product binary (`scripts/verify_check_modes.py`, R4).
11. `mise.toml` exactly as in section 11, and `ODIN-PACKAGES.md`: the two packages,
    this document and the task.
12. Run the whole type check, the safety check and
    `python3 -B tests/app_workflows/check.py source` and
    `python3 -B tests/app_shell/check.py source`.
13. Write `implementation.md` in the notes directory of this slice (outside the
    checkout): every test, proof, driver mode and mutant as NOT RUN, each
    difference from this design, and the likely trouble in the build phase:
    * whether opening the catalog leaves the times of `catalog.sqlite` alone. If it
      does not, I2 breaks and the screen reads every second (`real`, step 6);
    * stack use of the package and catalog calls on the worker thread;
    * two uses of SQLite, catalog and package store, on the worker beside the run
      store;
    * the glyphs ← ↑ ↓ → − in the system font;
    * the exact test counts in the mise task.
