# Schedules and routines that really fire

Slice `noko-schedules` (N04), base `7743820`. Status: implemented, type checked and reviewed by reading only. Nothing in this slice has been built, run, tested, model checked or proved, so N04 stays open. Statements in section 2 describe the code before this slice. Section 13 lists where the code differs from this design.

Rust evidence is at `3c7ee38`, read with `git show`.

## 1. Goal

While `noko events serve` runs, a cron source in `events.json` and an active routine in a named routine store start their workflow at the scheduled second. If the previous run is still going, the overlap rule decides what happens.

## 2. Current gap

| Fact | Where |
|---|---|
| The server never looks at a clock. Each pass reaps children and polls the socket for 50 ms | `odin/cmd/noko/events_emit_serve_darwin.odin:785-833` (`ees_loop`) |
| Schedule, paused and overlap are decoded, then dropped: only `id` and `kind` are kept | same file, `Ees_Source` at line 69 and `ees_collect` at line 295 |
| The overlap decision exists, but its only callers take counts typed by a person | `odin/occurrence/overlap.odin:136` (`admit`), `odin/cmd/noko/events_occurrence_darwin.odin` |
| `noko events schedules` prints next times and starts nothing | `odin/cmd/noko/events_schedules_darwin.odin`, `odin/eventschedules/calendar.odin:82` |
| Routines are stored and simulated only. The help says that no workflow is launched | `odin/cmd/noko/routine_darwin.odin:28`, `routine_serve_darwin.odin:45` |
| A workflow with a required parameter cannot become a routine, so `task` could never reach a workflow | `routine_darwin.odin:366`: `select_head_plan_inputs` with empty inputs |
| `routine create` works only with explicit catalog variables, not with the default catalog under HOME | `routine_darwin.odin:368`: `catalog_read_root` |

The path from an event to an agent run already works: `ees_process` in `events_receipts_darwin.odin:199` with once-only receipts, the launch grant, four run slots and reaping. This slice adds the clock and the overlap state in front of it.

### Rust behaviour

`crates/services/noko-events/src/sources/registry.rs`, `run_cron_with_clock` (line 674):

* polls every 250 ms and starts with `last_checked = now - 1`, so nothing is caught up after a restart;
* looks at `max(last_checked + 1, now - 3600) ..= now` and collapses every match into one fire;
* with a run active: skip drops, queue holds one, cancelRunning aborts and then starts, concurrent starts;
* never moves `last_checked` backwards;
* sends payload `{}`; a skipped occurrence leaves no receipt; paused sources do not run.

Rust routines did not fire. `noko-registry/src/routine/service.rs:204` writes `sources/ID-cron.json` and `bindings/ID-binding.json`, but no production code that reads them was found: `events serve` reads only `events.json`. `record_routine_run_completion` (`noko-store-sqlite/src/routine.rs:317`) has only test callers.

## 3. User journey

Cron source. `events.json` in the event folder:

```json
{"sources":[{"kind":"cron","id":"nightly","schedule":"0 0 2 * * *","overlap_policy":"skip"}],
 "rules":[{"id":"r1","source":"nightly","workflow":"report","input_template":{}}]}
```

`overlapPolicy` is accepted too (`odin/eventschedulefile/decode.odin:149`). This slice does not change the file format.

```
noko events serve --authorize-launch --claude /path/claude --workdir /path/work --home /path/home
```

At 02:00:00 UTC the workflow starts. `noko events list` shows source `nightly`, event `at.20270115T020000Z` and the run number; `noko session show N` shows the run.

Routine:

```
noko routine create --routine-store /private/routines --name triage --task "Sort new mail" \
  --workflow mail --catalog-token TOKEN --every 30m --policy queue --request-id R
noko events serve --routine-store /private/routines --authorize-launch ...
```

At every :00 and :30 the workflow `mail` starts, and its parameter `task` is "Sort new mail". `noko routine disable` stops it without restarting the server.

## 4. Rules

1. **Once.** One occurrence starts at most one run per rule, across restarts, crashes and two servers. The event id is `at.YYYYMMDDTHHMMSSZ` of the scheduled second and the existing receipt log refuses a repeat.
2. **Overlap.** *Active* means a run that this server started for this schedule and that has not ended.

| Policy | A tick while a run is active |
|---|---|
| skip (default) | dropped |
| queue | waits, oldest first, up to the cap (default 1, at most 16); beyond it dropped |
| cancelRunning | the active run is stopped, and the new run starts after it ended |
| concurrent | starts; a routine cap counts active runs, and at the cap the tick is dropped |

3. **Collapse.** Several ticks missed while the server was busy or the machine slept become one occurrence, the latest, if it is at most 3600 s old. Older ones are dropped.
4. **No catch-up after a restart.** The second in which the server starts may fire.
5. **Clock moved back:** nothing fires until time passes the last decided second.
6. **A paused source, a source without a rule, and a disabled, completed or deleted routine never fire.** The routine store is read again just before a routine fires.
7. **A routine starts only the workflow snapshot it was approved for.** After a workflow update the occurrence leaves a `failed` receipt with "routine workflow changed".
8. **The launch grant, the access ceiling, `--read-only` and `--mock-scenario` keep their meaning** (`noko-events-agents.md`). Without a grant, an agent workflow gets a `failed` receipt and nothing starts.
9. **One server fires the schedules of an event folder, and one fires those of a routine store.** A second server still serves HTTP events and takes over within 5 s after the first ends.
10. **The server stays responsive.** At most one occurrence is handed over per pass, in rotating order.
11. **`--limit` counts** one for each occurrence that was settled, as for HTTP events. An occurrence whose items are all duplicates does not count.

### Differences from Rust

| Difference | Why |
|---|---|
| The event id is the scheduled second, not a random UUID | Two servers or a restart cannot fire one occurrence twice |
| `occurred_at` is the scheduled second, not the time of dispatch | A retry writes the same envelope |
| Active covers the whole agent run, not only its launch | Otherwise skip would allow two agents at once |
| cancelRunning waits for the old run without blocking the server, and kills after 60 s | Bounded, and other events are still served |
| Routines fire | Rust stored them for a reader that did not exist |
| At most four agent runs at a time, for all sources together | Existing limit of N03. An occurrence without a slot waits and is replaced by a newer one |
| A folder lock allows one firing server | The overlap rule would not hold across two |
| Queue caps above 16 act as 16, with one line on standard error | Bounded memory |

## 5. Packages and API

### 5.1 New pure package `odin/schedulefire`

It imports `odin/eventschedules` and `odin/occurrence` only. It cannot live in `odin/eventsserve`, whose gate allows only `core:` and `base:` imports. File `odin/schedulefire/schedulefire.odin`, complete:

```odin
// Package schedulefire decides when one schedule fires and applies its overlap
// rule. It holds no clock, file, process or allocation: the host passes the
// time and the number of running runs and acts on the answer.
package schedulefire

import sch "../eventschedules"
import oc "../occurrence"

// Verification only. Production builds leave it empty.
MUTANT :: #config(SCHEDULES_MUTANT, "")
#assert(
	MUTANT == "" || MUTANT == "ignore_overlap" || MUTANT == "stuck_clock" || MUTANT == "queue_inclusive" ||
	MUTANT == "newest_first",
)

// Waiting occurrences of one schedule. A larger configured cap is clamped.
QUEUE_MAX :: 16

Spec :: struct {
	schedule: oc.Schedule,
	rule:     oc.Resolved,
}

// What the host does now. Nothing else changes outside State.
Act :: enum u8 {
	None,
	Fire, // hand the returned second over, then call settle
	Cancel, // stop the running runs of this schedule and call tick again
}

// One admitted occurrence at a time is current until settle. Plain data.
State :: struct {
	last_checked: i64, // every second up to here is decided
	next:         i64, // least match after last_checked, when has_next
	current:      i64, // when has_current
	queue:        [QUEUE_MAX]i64, // oldest first
	queued:       int,
	skipped:      u64,
	has_next:     bool,
	has_current:  bool,
	blocked:      bool, // current was offered and found no free slot
}

// Zero in max_queued means the default of one. clamped reports a lower bound
// than configured.
spec_make :: proc "contextless" (schedule: oc.Schedule, policy: oc.Policy, cap: u32) -> (spec: Spec, clamped: bool) {
	spec = {schedule = schedule, rule = {policy = policy}}
	#partial switch policy {
	case .Queue:
		wanted := cap if cap != 0 else 1
		clamped = wanted > QUEUE_MAX
		spec.rule.max_queued = min(wanted, QUEUE_MAX)
	case .Concurrent:
		spec.rule.max_concurrent = cap
	}
	return spec, clamped
}

// Nothing at or before last_checked ever fires.
init :: proc "contextless" (spec: ^Spec, last_checked: i64) -> State {
	s := State{last_checked = last_checked}
	advance(&s, spec, last_checked)
	return s
}

@(private)
advance :: proc "contextless" (s: ^State, spec: ^Spec, now: i64) {
	when MUTANT != "stuck_clock" {
		s.last_checked = max(s.last_checked, now)
	}
	second, found, ok := sch.next_fire(spec.schedule, false, s.last_checked)
	s.next, s.has_next = second, found && ok
}

// The latest match in (last_checked, now], at most MAX_AGE_SECONDS old.
@(private)
latest_due :: proc(s: ^State, spec: ^Spec, now: i64) -> (second: i64, found: bool) {
	work: oc.Work
	at, hit, err := oc.previous_occurrence(&spec.schedule, {}, {secs = now, nanos = 1}, &work)
	if err != .None || !hit || at <= s.last_checked || at < now - oc.MAX_AGE_SECONDS {
		return 0, false
	}
	return at, true
}

@(private)
promote :: proc "contextless" (s: ^State, active: u32) {
	if s.has_current || s.queued == 0 || active != 0 {
		return
	}
	s.current, s.has_current, s.blocked = s.queue[0], true, false
	for i in 1 ..< s.queued {
		s.queue[i - 1] = s.queue[i]
	}
	s.queued -= 1
}

// One pass. active is the number of running runs of this schedule and room is
// true when the host has a free run slot.
tick :: proc(s: ^State, spec: ^Spec, now: i64, active: u32, room: bool) -> (act: Act, second: i64) {
	when MUTANT != "newest_first" {
		promote(s, active)
	}
	if s.has_next && now >= s.next {
		at, due := latest_due(s, spec, now)
		advance(s, spec, now)
		if due {
			admit(s, spec, at, active)
		}
	}
	when MUTANT == "newest_first" {
		promote(s, active)
	}
	if !s.has_current {
		return .None, 0
	}
	if s.blocked {
		return (.Fire if room else .None), s.current
	}
	if spec.rule.policy == .Cancel_Running && active > 0 {
		return .Cancel, s.current
	}
	return .Fire, s.current
}

@(private)
admit :: proc "contextless" (s: ^State, spec: ^Spec, at: i64, active: u32) {
	busy := active + (1 if s.has_current else 0)
	when MUTANT == "ignore_overlap" {
		busy = 0
	}
	rule := spec.rule
	when MUTANT == "queue_inclusive" {
		rule.max_queued += 1
	}
	decision, _ := oc.admit(rule, {active = busy, queued = u32(s.queued)})
	switch decision {
	case .Start, .Cancel_And_Start:
		// A newer occurrence replaces one that never got a slot.
		if s.has_current {
			s.skipped += 1
		}
		s.current, s.has_current, s.blocked = at, true, false
	case .Enqueue:
		if s.queued < QUEUE_MAX {
			s.queue[s.queued] = at
			s.queued += 1
		} else {
			s.skipped += 1
		}
	case .Skip, .Reject_Full:
		s.skipped += 1
	}
}

// The host offered current. busy means that a rule found no free slot, so the
// same occurrence is offered again. Under skip, an occurrence that fell due
// while the host was occupied by this one is skipped.
settle :: proc(s: ^State, spec: ^Spec, now: i64, busy: bool) {
	if busy {
		s.blocked = true
		return
	}
	s.has_current, s.blocked = false, false
	if spec.rule.policy == .Skip && s.has_next && now >= s.next {
		advance(s, spec, now)
		s.skipped += 1
	}
}
```

`init` for a cron source gets `now - 1`. For a routine it gets `max(now - 1, anchor_ms / 1000)`, so nothing fires for a time before the routine became active. When a routine changes, call `init` again with the old `last_checked`; its queue and waiting occurrence are dropped.

### 5.2 Options, `odin/eventsserve/args.odin`

* `Options.routine_store: string` and `Value_Option.Routine_Store`, spelled `routine-store`. `apply_value` stores it.
* After the verb is known, `emit` with this option returns `{reason = "--routine-store belongs to events serve"}`, exit 2.
* The host checks that the path is absolute (`ees_absolute`), else exit 2 with `--routine-store must be an absolute path`.

### 5.3 Host changes in `odin/cmd/noko`

`events_emit_serve_darwin.odin` has 961 lines and the limit is 1,000. Add at most 30 lines there; everything else goes into the new file.

```odin
Ees_Source :: struct {
	id, kind: string,
	schedule: oc.Schedule, // cron only, as are the next two
	overlap:  sch.Overlap,
	fires:    bool, // cron and not paused
}

Ees_Rule :: struct {
	id, source, workflow: string,
	template:             int, // node of the rule input_template, unused for a routine
	routine:              bool, // the payload members are offered as inputs
	authority:            [16]u8, // routine only: the approved snapshot
	sequence:             i64,
}
```

`ees_collect` fills the source with `sch.parse(source.schedule)`; a failed parse of a cron source adds to `visit.diagnostics`.

`events_agents_darwin.odin`:

```odin
Ees_Slot :: struct {
	pid:        i32, // zero when free
	run_id:     u64,
	tag:        u32, // the schedule that started it, zero for any other event
	cancelling: bool,
	since:      time.Tick, // of the cancel
}

// new field of Ees_Agents: the tag given to the next spawn
tag: u32,

ees_agents_tagged :: proc(a: ^Ees_Agents, tag: u32) -> u32  // running runs of one schedule; tag 0 gives 0
ees_agents_cancel :: proc(a: ^Ees_Agents, tag: u32)         // SIGTERM once per slot, never waits; tag 0 does nothing
```

* `ees_agents_spawn` stores `a.tag` in the slot.
* `ees_agents_reap`: a slot that is still running, has `cancelling` and is older than `EES_KILL_LIMIT` goes to `ees_agents_kill`.
* `ees_agents_finish` does not signal a slot again that is already `cancelling`.

`events_dispatch_darwin.odin`:

```odin
Ees_Load :: enum u8 {Ok, Missing, Inactive, Changed, Refused}

ees_workflow_load :: proc(owner: ^catalog.Owner, id: string, inputs: ph.Inputs, out: ^Ees_Workflow,
	allocator: mem.Allocator, offered: ^[dynamic]evs.Pair = nil, expected: i64 = 0) -> Ees_Load

// Compiles with the offered values that the workflow declares. The others are
// removed from offered, so the child gets exactly the bound ones.
ees_open_offered :: proc(bytes: []u8, offered: ^[dynamic]evs.Pair, caps: fp.Capabilities) -> (fp.Plan, fp.Diagnostic)
```

`ees_open_offered` compiles with all offered values. On `.Unknown_Binding` it reads the index from `diagnostic.at.segments[0].index`, removes that value with `ordered_remove` and compiles again. The list shrinks each time, so there are at most 12 compiles. Return the diagnostic unchanged if the root is not `.Bindings`, `at.count` is 0 or the index is out of range. This keeps `flowplan` the only reader of workflow source and needs no change there.

`ees_dispatch` for a routine rule:

* The offered pairs are the string members of the payload object, in order.
* If `owner.root.authority != rule.authority`, or the load returns `.Changed` (the head sequence is not `expected`), the result is `failed`, "routine workflow changed". A snapshot is immutable and its hash is verified on read, so authority and sequence identify the approved source.
* `Agent_Request.inputs` is the reduced list.

The switch in `events_agent_child_darwin.odin:43` gets `.Changed` with `.Conflict`.

`events_receipts_darwin.odin`: `ees_process` gets `rules: []Ees_Rule` after `run` and reads it instead of `run.config.rules`. The two present callers pass `run.config.rules[:]`.

### 5.4 New host file `odin/cmd/noko/events_schedule_darwin.odin`

```odin
EES_REFRESH :: 5 * time.Second

Ees_Notice :: enum u8 {Events_Locked, Store_Locked, Store_Unreadable, Too_Many, Shadowed, Queue_Clamped}

Ees_Schedule :: struct {
	tag:     u32, // never zero and never reused
	source:  int, // index in config.sources, -1 for a routine
	routine: routinestore.Snapshot, // owned; empty for a cron source
	spec:    sf.Spec,
	state:   sf.State,
	fired:   u64, // occurrences settled with at least one new item
}

// lifetime: owned by ees_serve. rows and routine snapshots use context.allocator
// and are released by ees_schedules_close before the command arena ends.
Ees_Schedules :: struct {
	rows:                [dynamic]Ees_Schedule,
	store:               string, // borrows argv, empty without --routine-store
	store_fd:            i32, // -1 when closed
	last_tag:            u32,
	cursor:              int,
	events_held:         bool, // this server fires the cron sources
	store_held:          bool, // this server fires the routines
	readable:            bool, // the last read of the routine store worked
	lock_tried, refreshed: time.Tick,
	said:                bit_set[Ees_Notice], // each line is printed once until its cause ends
}

ees_schedules_open  :: proc(server: ^Ees_Server) -> (reason: string, exit: int)
ees_schedules_pass  :: proc(server: ^Ees_Server, allocator: mem.Allocator)
ees_schedules_close :: proc(s: ^Ees_Schedules)
```

`Ees_Server` gets the field `schedules: Ees_Schedules`.

**Open**, before the listener is bound:

1. One row for each source with `fires` that has at least one rule. Map `sch.Overlap` to `oc.Policy` with a switch, never by number: the two enums are ordered differently. The cap is 0.
2. With `--routine-store`: open the folder with `O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC` and list active routines (rule in 5.5). `.Missing_Store` means none yet. Any other error refuses the start with `routine store refused: ` and `routine_error_name`, exit 1.
3. Take the locks unless read-only.

**Locks.** `flock(fd, LOCK_EX | LOCK_NB)` on the open descriptor of the event folder (`config.root_fd`) and on `store_fd`. No file is created. The kernel releases them when the process ends, and children do not inherit them because they are spawned with CLOEXEC_DEFAULT. While a lock is not held its rows do not tick; try again every `EES_REFRESH`. Once it is taken, call `init` with the current time minus one for those rows. Print once: `noko: events serve: another server fires these schedules`. A read-only server takes no lock and writes nothing, and its rows tick.

**Replaced store.** Routine rows, their link and the store lock belong to one directory identity (device and inode). Every read compares the path with it before and after listing, and the page itself names the directory it read (`Page.bound_device`, `Page.bound_inode`), because the path can change and change back between those samples. A missing store gives an empty result with no identity, which only removes rows. On a change, on a page of another directory, or when the identity cannot be told, the routine rows are removed, the lock is released and nothing fires until a later read matches, from that second on; running agents are left alone, and new rows get new tags. A newly taken lock reads the store again before anything fires, from the current time on.

**Pass**, at most one hand-over:

1. Return if stopped or if there are no rows and no store. Retry a missing lock when 5 s have passed.
2. Read the time in seconds once.
3. Routines, when the store is held (or read-only) and either 5 s have passed since `refreshed`, or a *copy* of some routine's state answers `.Fire` to `tick`, or `.Cancel` while a run of it was not yet asked to stop: refresh (5.5), so that no effect rests on a replaced store. `tick` changes only the state it is given, so the copy is a free look ahead.
4. Starting at `cursor`, call `tick` for each row that may tick, with `ees_agents_tagged` and `ees_agents_free(...) >= 0`. Skip routine rows while `readable` is false.
5. `.Cancel`: `ees_agents_cancel(tag)`, go on. `.Fire`: hand over, then stop the pass.
6. Move `cursor` behind the row that fired, else leave it.

**Hand over** one row and second:

1. `virtual.arena_free_all` was done by the caller, see 5.6.
2. Build the source id, the rules, the payload text, the event id with `oc.event_key` and `Envelope{occurred_at = second}`. Parse the payload with `evs.parse`, render the envelope and check it with `evs.admit_envelope`. A refusal here is an internal fault: print a line and settle.
3. Set `agents.tag = row.tag`, call `ees_process`, then set `agents.tag = 0` on every path.
4. Read the time again and act on `done`:

| Result | Action |
|---|---|
| `Ok` | `settle(busy = false)`. If any item is not a duplicate: `fired += 1` and `evs.limit_step` |
| `Busy` | `settle(busy = true)`. The same event id is offered again when a slot is free; settled rules answer as duplicates |
| `Contended` | no `settle`: another writer held the receipt log. The occurrence stays current, without waiting for a slot, and a later pass offers it again under the overlap rule. `fired` and `--limit` are unchanged |
| `Stopped` | leave the state; the loop ends. No receipt was written |
| `Log_Failed` | `settle(busy = false)` and one line with source and event id. It is not repeated, because an agentless run may already have finished |

### 5.5 Routines

* List with `routinestore.list(store, ROUTINE_PRINCIPAL, {has_status = true, status = .Active, limit = routine.LIST_MAX})`. With a full page print once that only the first 1000 routines fire.
* Compare by id. Same revision: keep the row. New revision: take the new snapshot and call `init` with the old `last_checked`. Not listed any more: destroy the snapshot and remove the row. Its running agent goes on, as in Rust. New: a new tag.
* Taking a snapshot out of the page: copy it, set the page item to `{}`, then `destroy_page`. `destroy` on an empty snapshot does nothing.
* An error sets `readable = false` and prints one line. No routine fires until a read works again. `.Missing_Store` is an empty list.
* Schedule: `0 */N * * * *` through `sch.parse`, UTC. Policy: `.None` and `.Skip` are skip; the cap comes from the record.
* Skip a routine whose source id is also in `events.json`, with one line.
* Ids: source `ID-cron`, rule `ID-binding`, the names Rust used and that `routine serve` already reports.

Payload, an object of strings in this order: `routineId`, `routineName`, `task`, `completionCriteria`, `instruction`, `scheduledAt`, `scheduledLocalTime`, `previousScheduledAt`, `previousScheduledLocalTime`, `firedAt`, `timezone`. Leave out `completionCriteria` and `instruction` when absent or blank. Times use `oc.format_second`, for example `2027-01-15T08:00:00Z`; local equals UTC and `timezone` is `UTC`. The previous time is `previous_occurrence` with `{second, 0}`. `firedAt` is the time of the hand-over.

A workflow receives only the values whose names it declares as parameters.

**Admission.** `routine_admit` in `routine_darwin.odin` gets one more parameter, `offer: Routine_Offer`:

```odin
Routine_Offer :: struct {criteria, instruction: bool} // present and not blank

routine_offer :: proc(criteria, instruction: string) -> Routine_Offer
// The names a routine offers, each with one fixed value.
routine_offered_names :: proc(offer: Routine_Offer, allocator: mem.Allocator) -> [dynamic]evs.Pair
```

* Root: with explicit catalog variables exactly as now. Otherwise `catalog_cli_root(.Read, "noko: routine: ")` and `catalog_cli_open`.
* First the present `select_head_plan_inputs`. If it returns `.Invalid_Input` or `.Conflict`, try the second way: `registry_detail` with source, then require the same authority, an active head and exactly `sequence`; compile with `ees_open_offered`, the fixed value `routine` for every name and `ph.definition_caps()`; the link takes revision and instance from `fp.summary`. Wipe and free the source bytes, free the head id and release the plan on every path.
* The fixed values make the link the same for create and for a later `set-status active`, which compares links. Criteria and instruction cannot change after create.
* The catalog owner stays open until `routine_admission_close`, as now. Add `has_selection`, and finish the selection only when it is set.
* A workflow that requires a parameter a routine does not offer stays `unapproved`.

The stored format of routines does not change.

### 5.6 Loop

In `ees_loop`, directly after `ees_agents_reap`:

```odin
virtual.arena_free_all(&request)
ees_schedules_pass(server, allocator)
if server.tracker.stopped || hookintake.stop_requested() {
	break
}
```

`input.line` is not in this arena, and no reply is alive at this point.

### 5.7 Query

`events_status_darwin.odin`: a third query `eventSchedules`, a list of non-null `EventSchedule`:

| Field | Type | Meaning |
|---|---|---|
| `id` | String! | source id |
| `kind` | String! | `cron` or `routine` |
| `nextFireTime` | String | `format_second`, null when none |
| `overlapPolicy` | String! | `oc.policy_name` |
| `active`, `queued` | Int! | running runs, waiting occurrences without the current one |
| `fired`, `skipped` | Int! | since the server started; a changed routine starts again at 0 skipped |
| `firing` | Boolean! | false while another server holds the lock or the store cannot be read |

Resize the arrays and add the name to `ees_authorize`. The two present queries stay as they are.

## 6. Ownership and failures

* One thread. No new thread, callback or handle type.
* `Ees_Agents` holds process ids and `Ees_Schedules` holds descriptors. Both live once in `Ees_Server`, are used by pointer and are never copied. `sf.State` is plain data and may be copied.
* `ees_serve` calls `defer ees_schedules_close(&server.schedules)` before `ees_schedules_open`; `store_fd` is set to -1 first. Close destroys each snapshot, deletes `rows`, closes `store_fd` and is safe on a zero or half-open value apart from the descriptor rule.
* Rows move when `rows` grows or shrinks. Hold no row pointer across a refresh; in a pass, take the pointer after the refresh.
* `ordered_remove` on rows only after `routinestore.destroy` of that row.
* Check every `append` and `make` that uses `context.allocator`. On failure print a line, set `readable = false` and keep the old rows.
* No `defer` assigns or frees a named result.

| Failure | Result |
|---|---|
| SIGKILL after the receipt, before the spawn | the occurrence is not repeated (existing order of N03) |
| SIGKILL during a run | the agent may live on, and a new server does not count it as active. Same as Rust; see section 11 |
| Machine sleeps for hours | one fire if the latest match is at most 3600 s old |
| Store folder made unsafe while serving | no routine fires; cron sources and HTTP go on |
| Child ignores SIGTERM under cancelRunning | killed after 60 s, then the new run starts |
| Agent workflow without a grant | one `failed` receipt per occurrence |

The receipt log is limited to 64 MiB (`EES_MAX_LOG`) and is read in full for each event. A schedule that fires every second reaches that limit after some months, and then every event is refused. That is an existing limit; section 11 lists it.

## 7. Files

New:

* `odin/schedulefire/schedulefire.odin`, `schedulefire_test.odin`, `model.qnt`
* `odin/schedulefire/proofs/Schedules.lean`, `odin/schedulefire/replay/main.odin`
* `odin/cmd/noko/events_schedule_darwin.odin`, `events_schedule_darwin_test.odin`
* `tests/schedules/check.py`

Changed:

* `odin/eventsserve/args.odin`, `eventsserve_test.odin`
* `odin/cmd/noko/`: `events_emit_serve_darwin.odin`, `events_agents_darwin.odin`, `events_dispatch_darwin.odin`, `events_receipts_darwin.odin`, `events_agent_child_darwin.odin`, `events_status_darwin.odin`, `routine_darwin.odin`, `routine_serve_darwin.odin`
* Text that says routines never run: `odin/operator/operator.odin:342`, `odin/operator/operator_test.odin:452`, `odin/operator/tests/check.py:899` and `:2073`, `tests/operator_consumer/main.odin:446`, `tests/routine/check.py:421`, `docs/migration/README.md:73`
* `mise.toml`: one task and one entry in `[tasks.test]`

Not touched: `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor`, `odin/occurrence`, `odin/eventschedules`, `odin/routine`, `main.odin`.

## 8. Proof and model

The calendar is already covered by `odin/occurrence` and `odin/eventschedules`. New is the state between ticks, so only that is modelled.

**Lean**, `Schedules.lean`, namespace `Schedules`. Time is `Nat`; `isMatch : Nat → Bool` is arbitrary. Model `latestDue`, `advance` and the admission of one tick as in section 5.1.

| Theorem | States |
|---|---|
| `due_is_new` | a selected second is greater than `lastChecked`, at most `now`, at least `now - 3600`, and matches |
| `decided_once` | after a tick `lastChecked` is at least the selected second, so a later tick selects a greater one |
| `clock_back_is_quiet` | `now ≤ lastChecked` selects nothing and leaves `lastChecked` unchanged |
| `skip_starts_idle` | under skip, a start implies no active run and no current occurrence |
| `queue_within_cap` | if `queued ≤ cap` before a tick, then also after it |

No `sorry`, `axiom` or `native_decide`; print the axioms of each. Failure control: replace the strict comparison with `lastChecked` in `latestDue` by `≤`; `decided_once` must fail.

**Quint**, `model.qnt`, module `schedules`. One schedule that matches every second, base time 0 in the model.

* Variables: `inp` (`op`, `policy`, `cap`, `now`, `room`, `busy`), `st` (all fields of `State` except `next`, plus `policy`, `cap`, `now`, `active`, `act`, `second`), `fired: List[int]` (settled seconds in order), `startedOver: int` (the largest number of runs active when a run started).
* Actions: `configure(policy, cap)`; `pass(dt, room)` with `dt` in `{-2, 0, 1, 3}`, which calls the tick; `settleOk(launches)` and `settleBusy`, enabled only after `act == "fire"`; `runEnds`, enabled with `active > 0`. `settleOk(true)` adds one active run; at most 4 are active.
* After `act == "cancel"` only `pass` and `runEnds` are enabled.

Invariant `safe`:

* `fired` is strictly increasing;
* skip, queue and cancelRunning: `startedOver == 0`;
* concurrent with a cap: `startedOver < cap`;
* `queued` is at most the cap, and the queue is increasing;
* every queued or current second is at most `lastChecked`.

Named runs: `skip_run`, `skip_settle_run`, `queue_run`, `queue_full_run`, `cancel_run`, `concurrent_cap_run`, `busy_run`, `collapse_run`, `clock_back_run`. A second initial state `initIgnoreActive`, in which admission sees 0 active runs, must violate `safe`.

**Replay**, `replay/main.odin`, in the form of `odin/eventsserve/agents_replay/main.odin`: calls `spec_make`, `init`, `tick` and `settle` with `* * * * * *` and compares `act`, `second`, the queue, `skipped` and the flags after every step. Model second 0 is `1_800_000_000`.

Not modelled: processes, files, locks, the routine store.

## 9. Tests

`B = 1_800_000_000` is 2027-01-15T08:00:00Z: 20,833 days after 1970-01-01 and 28,800 seconds.

### 9.1 Unit tests, `odin/schedulefire/schedulefire_test.odin`

Calls are `tick(now, active, room)`. Every state starts with `init(B - 1)`.

| Test | Expectation |
|---|---|
| U1 `fires_on_the_second` | `*/10 * * * * *`: `B` fires `B`; after settle `next` is `B+10`; `B+9` gives None; `B+10` fires `B+10` |
| U2 `missed_ticks_collapse` | same schedule, `B` settled: `B+47` fires `B+40`, `next` is `B+50`, `skipped` 0 |
| U3 `one_hour_is_the_limit` | `0 0 0 * * *`: `next` is `B+57600`. At `B+61200` it fires `B+57600`. In a fresh state `B+61201` gives None and `next` is `B+144000` |
| U4 `clock_back_is_quiet` | `*/10`, `B` settled: `B-100` and `B` give None; `B+10` fires |
| U5 `skip_drops_while_active` | every second, `B` settled: `B+1`, `B+2`, `B+3` with 1 active give None and `skipped` 3; `B+4` with 0 active fires `B+4` |
| U6 `skip_drops_what_fell_due_inside` | `B` fired, `settle(now = B+2)`: `skipped` 1, `B+2` None, `B+3` fires. The same with concurrent: `B+2` fires |
| U7 `queue_keeps_order` | queue 2, `B` settled: `B+1..B+3` with 1 active give `queued` 2, `skipped` 1. `B+4` with 0 active fires `B+1`. After settle, `B+4` with 0 active fires `B+2`, then `B+4` |
| U8 `queue_cap_is_bounded` | cap 0 gives 1; 16 gives 16, not clamped; 17 gives 16, clamped |
| U9 `cancel_waits_for_the_end` | cancelRunning, `B` settled: `B+1` with 1 active gives Cancel, again Cancel, then with 0 active fires `B+1`. If `B+2` comes first, `B+2` fires and `skipped` is 1 |
| U10 `concurrent_cap` | cap 2: 2 active gives None and `skipped` 1; 1 active fires. No cap: 4 active fires |
| U11 `busy_is_offered_again` | concurrent, `B` offered, `settle(busy)`: at `B` without room None, with room fires `B` |
| U12 `newer_replaces_blocked` | as U11, then `B+1` without room fires `B+1` and `skipped` is 1 |
| U13 `no_match_never_fires` | `0 0 0 30 2 *`: `has_next` is false; `B+86400` gives None |

`odin/eventsserve/eventsserve_test.odin`, `routine_store_belongs_to_serve`: `serve --routine-store /r` parses; `emit hook --routine-store /r`, a repeated option and a missing value are refused.

`odin/cmd/noko/events_schedule_darwin_test.odin`:

| Test | Expectation |
|---|---|
| H1 `slots_count_by_schedule` | four slots with tags 0, 7, 7, 9: 2 for 7, 1 for 9, 0 for 0 and 8 |
| H2 `offered_values_are_the_declared_ones` | a `noko-plan-1` source that declares `task` and `scheduledAt`: 11 offered names end as these two, in payload order, and the plan opens. A source that also requires `other` gives `.Missing_Binding` |
| H3 `overlap_names_map` | the four `sch.Overlap` values give the `oc.Policy` of the same name |

### 9.2 Process tests, `tests/schedules/check.py`

Same scaffolding as `tests/events_agents/check.py`: a private HOME, the fixture agent `tests/direct_run/fake_claude.py`, loopback only. Wait for facts with a deadline, not for a fixed time, except where a silence is the fact. Expected times come from Python `datetime`, never from `noko`.

Schedules are `* * * * * *` unless stated.

| Case | Expectation |
|---|---|
| S1 fires | a workflow without agents, no grant, `--limit 3`: the server ends by itself with 3 receipts. Every `event_id` matches `at\.\d{8}T\d{6}Z`, is the text form of `occurred_at`, lies between start and end of the test and is greater than the one before. Payload `{}` |
| S2 skip | agent in `hold`: wait for `skipped >= 3`. One ledger line, one receipt, `active` 1 |
| S3 queue | agent in `hold`: wait for `queued` 1 and `skipped >= 1`, note the time. Remove `mode`, kill the agent: a second agent starts, and its `occurred_at` is greater than the first and not after the noted time |
| S4 cancelRunning | `*/3 * * * * *`, agent in `hold`: wait for a second ledger line. The first pid is gone, and session 1 is `cancelled` |
| S5 concurrent | agent in `hold`: `active` reaches 4, and there are 4 ledger lines while it stays at 4 for 3 s |
| S6 two servers | the second prints the lock line and has `firing` false. SIGKILL the first: the second fires within 15 s. No `event_id` occurs twice in the log |
| S7 read-only | `--dry-run --limit 2` with a grant: the server ends by itself; no `receipts.jsonl`, no run folder, no ledger |
| S8 quiet sources | one paused source and one without a rule: `eventSchedules` is `[]`, and after 3 s there is no receipt |
| S9 restart | stop, wait 3 s, start: no receipt has a time between the stop and the second start |
| S10 HTTP goes on | while S2 holds: `/healthz` answers, and a posted event for a webhook source is dispatched and does not change `active` of the schedule |
| S11 routine | default catalog under HOME. Two routines with `--every 1m`: A with an agent workflow that declares `task`, B whose workflow is updated after create. Within 75 s A has one receipt: source `ID-cron`, rule `ID-binding`, `occurred_at % 60 == 0`, payload `scheduledAt` 60 s after `previousScheduledAt`, and the agent prompt contains the task text. B has a `failed` receipt, "routine workflow changed". Disable A. After B's second receipt A still has one |
| S12 refused | store folder with mode 0755: exit 1, no ready line. Relative path and `emit --routine-store`: exit 2. A workflow that requires `other`: `routine create` gives `unapproved` |

S11 waits for real minutes and takes up to 140 s. Run it beside the other cases, not after them. There is no way to set the clock in the shipped program.

### 9.3 Mutation controls

`-define:SCHEDULES_MUTANT=NAME`; the shipped value is empty and an `#assert` lists the names.

| Mutant | Change | Must fail |
|---|---|---|
| `ignore_overlap` | admission sees no active run | U5; replay of `skip_run`; S2 on a real build |
| `stuck_clock` | the decided second does not advance | U1; replay of `clock_back_run` |
| `queue_inclusive` | one more place in the queue | U7; replay of `queue_full_run` |
| `newest_first` | a new tick goes before the queue | U7 |

S2 must reject `ignore_overlap` because a second ledger line appears. Check the reason, not only the failure.

## 10. Task

After `verify:events-agents`; append `"verify:schedules"` to `[tasks.test] depends`.

```toml
[tasks."verify:schedules"]
description = "Verify that schedules and routines fire: package boundaries, Lean, Quint with production replay, the overlap rule, mutation controls and the real server with a fixture agent"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/schedulefire --require odin/occurrence --require odin/eventschedules --forbid odin/cmd --forbid odin/catalog --forbid odin/eventsserve --forbid odin/routine --forbid odin/runhost --forbid vendor
python -B "$deps" odin/cmd/noko --require odin/schedulefire --require odin/routine/store
.raven/raven lean prove odin/schedulefire/proofs/Schedules.lean
.raven/raven quint check odin/schedulefire/model.qnt
quint run odin/schedulefire/model.qnt --main=schedules --invariant=safe --max-samples=2000 --max-steps=20 --seed=12345 --backend rust --verbosity=1
python -B tests/schedules/check.py
'''
```

`tests/schedules/check.py` runs three jobs at once: proof audit with its failure control, named runs, replay and replay mutants; unit and host tests by exact count with unit mutants; process cases with the process mutant. Take compile modes from `scripts/check_modes.py`.

## 11. Left open

* `lastRunAt` and `runCount` of a routine stay empty. The receipts and sessions hold the evidence.
* `deactivateWorkflowOnCompletion`, and overlap defaults written in a workflow.
* Time zones other than UTC, and other cron expressions for routines.
* A default routine store: the folder must be named.
* The queue is in memory, as in Rust. After a crash, an agent left behind is not counted as active.
* Rotation of `receipts.jsonl`.
* A waiting occurrence with several rules, of which some already started, may be replaced by a newer one under concurrent or cancelRunning. Its remaining rules then have no receipt.
* File, chat and Matrix sources (N47 to N49).

**Gekko gaps:** none. This slice has no window, drawing or platform interface code.

## 12. Implementation steps

1. Create `odin/schedulefire/schedulefire.odin` with the text of 5.1. Write U1 to U13. Run `odin check odin/schedulefire -vet -no-entry-point`.
2. `args.odin`: the option of 5.2 and its test.
3. `events_agents_darwin.odin`: slot fields, `tag`, `ees_agents_tagged`, `ees_agents_cancel`, the kill bound in `ees_agents_reap`, and `ees_agents_finish`. Keep `ees_agents_kill` private to the file.
4. `events_receipts_darwin.odin`: the `rules` parameter; change both callers.
5. `events_dispatch_darwin.odin`: `ees_open_offered`, the new parameters, `.Changed`, the routine branch of `ees_dispatch`. Add `.Changed` in `events_agent_child_darwin.odin`.
6. `events_emit_serve_darwin.odin`: `Ees_Source`, `Ees_Rule`, `ees_collect`, the loop lines of 5.6, open and close in `ees_serve` (open after `ees_agents_prepare`, before `hookintake.listen`). In `EES_USAGE_SERVE` add the line `  [--routine-store ROOT]` before the grant text, and after the grant text: `Cron sources fire while the server runs. With --routine-store the active routines of ROOT fire too.` Check that the file has at most 1,000 lines.
7. Write `events_schedule_darwin.odin` (5.4, 5.5). Add the `// lifetime:` comment. Declare `flock` file-private, as `events_receipts_darwin.odin:19` does.
8. `events_status_darwin.odin`: the field `schedules` and the query of 5.7.
9. `routine_darwin.odin`: `Routine_Offer`, the second way of admission, the default catalog, `has_selection`. Pass the offer from `routine_write` (create: the command; activate: the stored record, read before it is destroyed) and from `routine_simulate`.
10. Texts. Find each old text with `git grep -F` and change every copy, also ones not listed in section 7:
    * `ROUTINE_HELP`: replace the sentences from "A local registry only." to "no workflow is launched." by "A local registry. Active routines fire while noko events serve runs with --routine-store ROOT. No other command starts them." and wrap the paragraph at 79 columns. The copy in `odin/operator/tests/check.py` must be byte-equal.
    * Group title: `local routine registry (records intent; active routines fire only under noko events serve --routine-store)`.
    * `ROUTINE_DIAGNOSTIC`: `Recorded locally. It fires only while noko events serve runs with this routine store.`
    * The comment at the top of `routine_darwin.odin`, and the row in `docs/migration/README.md`: cron sources and routines fire while `noko events serve` runs.
11. Write H1 to H3.
12. Write `Schedules.lean`, `model.qnt` and `replay/main.odin`.
13. Write `tests/schedules/check.py` from `tests/events_agents/check.py`. Copy the helpers; do not import the other gate, because importing it runs its module level.
14. Add the task of section 10 and the entry in `[tasks.test]`.
15. Run the type check that the current phase allows, then the safety check with `--base 7743820c97200fa46b9c5abe99a1391a44b29ce4`. Repair each finding or explain it with `// safety:`.
16. When builds are allowed: `mise run verify:packages`, `verify:schedules`, then `verify:events-agents`, `verify:events-emit-serve`, `verify:event-schedules`, `verify:routines`, `verify:check-modes` and `verify:safety`, and the operator checks whose text changed. Until then list each of them as NOT RUN in `notes/implementation.md`.

## 13. Where the code differs from this design

* A routine row first seen by a later refresh starts from the previous successful read of the store, not from the current second, so a routine activated just before a tick does not lose it between two reads. It still never fires for a time before its anchor.
* A store folder that did not exist at the start is opened again with each lock attempt. A folder that now names another directory is closed and locked anew. The line about another server is printed only when the lock is held elsewhere; any other lock failure says `cannot lock the schedule folder`.
* Schedule notices can precede the `ready` line on standard error, because the locks are taken and the store is read before the listener is bound.
* The Quint actions `settleOk` and `settleBusy` also advance the time, so that an occurrence can fall due while the host is occupied. `Inp` has the further field `launches`.
* The Lean model advances the decided second on every tick. No second between two matches is selected either way.
