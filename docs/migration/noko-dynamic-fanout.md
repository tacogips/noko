# Fan-out over items produced during the run (`noko-dynamic-fanout`, N29)

Base: `9b6f091c003b09ae7ef76bc98b7a0dd85127aa21`. Rust evidence: `git show 3c7ee38:crates/core/…`.
Everything about today's code comes from reading source at the base commit. Nothing was built or run.
Section 18 says what was checked.

| Area | Decision |
|---|---|
| Plan language | `noko-plan-2` gets a second form of `fanoutDecl`: `itemsFrom` instead of `items` |
| Items | 0 to 254, read from the successful result text of the step that fans out. Never stored a second time |
| Order | A free slot takes the next item at once. The join gets the results in item order |
| Failure | Fail-fast, as static waves today. Bad items fail the source step with a fixed reason |
| Journal | New `NOKORUN1` header version 5, only for plans with a dynamic fan-out. Frames do not change |
| Binding | The unused pair `NOKOHST2` + version-two header. Today's binary refuses it with `policy_validate` before it reads the journal |
| Existing runs | Header versions 1 to 4, their bytes, limits and scheduler stay exactly as they are |
| Two writers | Concurrency 2 with a worker that can write needs an explicit `writeOwnership` |

## 1. The gap

* A wave has 1 to 8 items written in the plan: `flowplan/schema.odin` `schema_edge` (`count == 8`),
  `flowplan/graph.odin` `Graph_Edge.items: [8]Span`, `flowrun/plan.odin` `Step.items: [MAX_ITEMS]Span`.
* Items reach a worker only through `fr.plan_item` (`runstate/journal.odin` `input_for`) and reach a gather
  only the same way (`runhost/data_host_darwin.odin` `join_source`).
* The scheduler runs a wave in batches and has eight status cells (`flowrun/machine.odin` `Wave`).
* Eight is also a stored-format limit: `runstore/image.odin` `canonical_key` (`t.item < 8`) and the route
  check in `canonical_record_slots`, `runstate/admission.odin` `worker_slot`, `sessiondiff/fold.odin`
  `ticket_shape_ok`.
* The durable window (`--durable-window`) runs up to 254 items, but they are also literals, in a fixed
  three-step plan with its own journal version. It is a different mode and is not changed.
* `noko/array-batch` followed by `noko/array-gather` works today only if the author repeats the batches by
  hand in `items` (`tests/data_steps/check.py` `gather_plan`). This slice makes the pair useful.

**User journey.** An agent, command or data step returns `{"files":["a.odin","b.odin"]}`. The next edge says
`"itemsFrom":"/files"`. `noko workflow run --store …` starts one worker per file and gives the join step a JSON
array of the results. After a crash, `resume` continues the same wave with the same items. If the step
returned something else, the run fails and the report says which rule was broken, without quoting the data.

## 2. Rust reference and differences

Sources: `noko-workflow/src/fanout.rs`; `noko-runner/src/runner/fanout.rs`, `fanout/{items,concurrent,
policy,child_initial}.rs`, `fanout_support.rs`; tests `fanout_items_deps.rs`, `local_fanout_execution.rs`.

| Topic | Rust | Here | Reason |
|---|---|---|---|
| Items source | Accepted output of the source step | Same: its result text | |
| Pointer | RFC 6901, `~0` and `~1` checked | Same, at most 1024 bytes and 64 segments, checked at compile time | Rust bounds only `contextFrom`. A bound is needed for fixed work |
| Repeated member names | Last one wins | Same | |
| Items | At most 256 | At most 254 | A run has 256 issues; the source and the join need two |
| Input size | 16,000,000 bytes | 65,536 bytes | The largest stored result of a step |
| Item size | No own limit | 1 to 4096 bytes, not blank, no NUL | The text rule of every worker input here |
| Item form | JSON value | A string is passed as its text; any other value as compact JSON | Worker inputs are texts here |
| Concurrency default | 1 | 1 | |
| Concurrency maximum | Host setting | 2 | `fr.MAX_CONCURRENCY` |
| Scheduling | Next item when a slot is free | Same | |
| Empty array | The join runs | Same, input `[]` | |
| Failure policy | fail-fast, collect-all, collect-partial | fail-fast only | Section 17 |
| Write ownership | No declaration and concurrency > 1 needs a read-only chain | Same rule for the one worker step | Audit decision 9 |
| `groupId` | Required | Not a member. It is the id of the source step | `join_source` already uses that id |
| Step budget | Not checked for the whole wave | All items and the join must fit before the first worker starts | Never launch work whose join cannot run |

`noko-workflow/src/dynamic.rs` limits *generated workflows*. It is not item fan-out and belongs to N30.

## 3. Invariants

1. Every item index is issued once, in rising order. At most `concurrency` workers are live.
2. The join is ready exactly once, after every item succeeded, and sees results in item order.
3. No worker starts unless the remaining budget covers all items and the join.
4. Items are a pure function of the plan and the stored source result. Replay derives the same items.
5. A source whose items are invalid is recorded as failed. It has no route and no worker starts.
6. Failure evidence that this feature adds is one of seven constant strings. It never holds a part of the result.
7. A run without a dynamic fan-out writes the bytes it writes today and keeps the limit of 8 items.
8. An older binary refuses a new run before it changes any file.
9. A surface that does not opt in refuses the plan. The default of the new capability is refusal.

## 4. Plan language

```json
{"fromStepId":"list","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
  "fanoutDecl":{"itemsFrom":"/files","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}}}}
```

| Member | Rule |
|---|---|
| `itemsFrom` | Required in this form. Text, `""` for the whole result or an RFC 6901 pointer |
| `concurrency` | Optional, 1 or 2, default 1 |
| `writeOwnership` | Optional object with exactly `mode`: `read-only` or `shared-workspace` |

`items`, `window` and `question` are unknown members in this form. `itemsFrom` is an unknown member under
`noko-local-v1` and `noko-plan-1`. A parameter reference is not accepted: the pointer is part of the
program. `{"param":…}` is `Wrong_Type`.

**Ownership.** A worker *can write* when its node is a command, or an agent whose effective level is above
`Read_Only`. The rule is checked after inheritance, with `Backing.access`:

| Worker | No `writeOwnership` | `read-only` | `shared-workspace` |
|---|---|---|---|
| Cannot write | accepted | accepted | accepted |
| Can write, concurrency 1 | accepted | `Invalid_Policy` | accepted |
| Can write, concurrency 2 | `Invalid_Policy` | `Invalid_Policy` | accepted |

The diagnostic is at the source step. Static waves are not touched by this rule: existing plans keep their
meaning. A plan may not combine a dynamic edge with a `question` (`Unsupported`).

A gather works unchanged: `itemsFrom` is `"/items"`, the member `noko/array-batch` writes its batches to.
`check_data` still requires the batch source.

## 5. Reading items

New file `odin/flowrun/dynamic.odin`. Pure, no allocation, no state.

```odin
package flowrun

MAX_DYNAMIC_ITEMS :: 254 // source + items + join == MAX_BUDGET
MAX_ITEMS_SOURCE  :: MAX_RESULT_BYTES
#assert(MAX_DYNAMIC_ITEMS + 2 == MAX_BUDGET)

// Why a fan-out cannot continue. Tags are not stored; the text below is.
Items_Refusal :: enum u8 {None, Source_Size, Json, Missing, Type, Count, Text, Join_Size}

// Finds the items without changing text. spans[k] is the raw JSON value of item k.
items_find   :: proc(text: []u8, pointer: string, spans: ^[MAX_DYNAMIC_ITEMS]Span) -> (n: u32, why: Items_Refusal)
// Turns the raw values into item texts in place. Only after items_find returned None for these bytes.
items_decode :: proc(text: []u8, spans: ^[MAX_DYNAMIC_ITEMS]Span, n: u32)
items_failure       :: proc(why: Items_Refusal) -> string // constant storage; "" for None
items_failure_known :: proc(text: []u8) -> bool           // exactly one of those constants
escaped_size        :: proc "contextless" (text: []u8) -> int // bytes between the quotes of the join form
```

`items_find`, in this order:

1. More than 65,536 bytes: `Source_Size`. (A pass after a join can hold more.)
2. `flowgraph.scan_json` refuses, including depth over 64: `Json`.
3. Resolve the pointer. In an object compare the decoded key with the decoded segment and keep the **last**
   match. In an array the segment must be `0` or digits without a leading zero, and below the length. No
   target: `Missing`.
4. The target is not an array: `Type`. Element 255 exists: `Count`.
5. Decode each element into a local `[MAX_TEXT_BYTES]u8` and test `text_valid`: `Text`.

One private procedure decodes one element and both public procedures call it, so they cannot disagree:

```odin
// Writes the text of the validated JSON value raw into out. A string gives its decoded
// text, any other value its bytes without white space outside strings. The write index
// never passes the read index, so out may be raw itself. fits is false when out is short.
@(private)
item_text :: proc "contextless" (raw: []u8, out: []u8) -> (n: int, fits: bool)
```

In place is safe because every escape is longer than what it stands for: `\n` 2 to 1, `\u00e9` 6 to at
most 3, a surrogate pair 12 to 4. Dropping the quotes and white space only shortens. Each element writes
only inside its own span, and `items_decode` takes the spans found before, so it never scans changed bytes.
Escapes inside a non-string value are copied unchanged. Number spelling is kept.

The scanner's helpers in `flowgraph` are private to that package. Write `value_end` and `item_text` here
over bytes that `scan_json` accepted. Do not change `flowgraph`.

Failure texts, `{"status":"failed","op":"fanout","reason":"R"}`:

| Refusal | `R` | Step that fails |
|---|---|---|
| `Source_Size` | `source_size` | source |
| `Json` | `items_json` | source |
| `Missing` | `items_missing` | source |
| `Type` | `items_type` | source |
| `Count` | `items_count` | source |
| `Text` | `item_text` | source |
| `Join_Size` | `join_size` | the worker whose result no longer fits |

## 6. Packages and API

Dependencies do not change: `flowplan` still imports only `agentaccess` and `datastep`; `flowrun` already
imports `flowgraph`. New code goes into new files; shared files get the lines listed here.

**`flowplan`**, new `dynamic.odin`:

```odin
MAX_ITEMS_POINTER :: 1024
MAX_POINTER_SEGMENTS :: 64
Items_Source :: struct {dynamic_items: bool, pointer: string} // pointer borrows the plan
items_source :: proc(p: ^Plan, i: Edge_Index) -> (Items_Source, bool)
@(private) Write_Ownership :: enum u8 {Unstated, Read_Only, Shared_Workspace}
@(private) schema_dynamic :: proc(s: ^Schema, decl: u32) -> bool
@(private) dynamic_edge   :: proc(s: ^Schema, edge: ^Graph_Edge, decl: u32)
@(private) check_dynamic  :: proc(b: ^Backing) -> Diagnostic
@(private) admit_dynamic  :: proc(b: ^Backing, caps: Capabilities) -> Diagnostic
```

* `Graph_Edge` gains `dynamic_items: bool, pointer: Span, ownership: Write_Ownership`. The bool is needed
  because `""` is a valid pointer. `Graph` stays below its 64 KiB assert (about 41 KiB by hand count).
* `Edge_View` gains a last field `dynamic_items: bool`. `edge` reports `wave = true, items = 0`, as for a window
  edge, so a consumer that expects literal items refuses it.
* `Capabilities` gains `dynamic_items: bool`. `Denial` gains `Dynamic_Items` at the end.

**`flowrun`**: `Step` gains `dynamic_source, dynamic_worker: bool, items_from: Span`; `Plan` gains `dynamics: int`.

```odin
plan_dynamic        :: proc(p: ^Plan) -> bool              // p.dynamics > 0
plan_dynamic_source :: proc(p: ^Plan, step: u32) -> bool
plan_dynamic_worker :: proc(p: ^Plan, step: u32) -> bool
plan_items_from     :: proc(p: ^Plan, step: u32) -> string // borrows the plan
sched_open_dynamic  :: proc "contextless" (s: ^Sched, t: Ticket, r: Route) -> bool
```

**`runstate`**, new `dynamic.odin`:

```odin
item_limit     :: proc "contextless" (h: Header) -> u32 // 254 when h.dynamic, else fr.MAX_ITEMS
keeps_evidence :: proc(plan: ^fr.Plan, h: Header, step: u32) -> bool
items_refusal  :: proc(s: ^Workspace) -> fr.Items_Refusal
```

**`runhost`**: new `dynamic_host_darwin.odin` with `restate_refusal` and `dynamic_join_items` (section 10).

## 7. Scheduler

`Wave` gains `dynamic_items: bool, next, done: u32`. A dynamic wave never reads or writes `batch_*` or `status`.
All three procedures live in `odin/flowrun/dynamic_sched.odin`:

```odin
// The dynamic form of settling a Fanout route. Zero items make the join ready at once.
sched_open_dynamic :: proc "contextless" (s: ^Sched, t: Ticket, r: Route) -> bool {
	if s.phase != .Running || s.has_wave || !sched_is_live(s, t) || r.kind != .Fanout {return false}
	if r.n > MAX_DYNAMIC_ITEMS || r.c < 1 || r.c > MAX_CONCURRENCY {return false}
	clear_live(s)
	s.has_ready = false
	if r.n == 0 {
		s.has_ready, s.ready = true, r.join
		s.joins += 1
		return true
	}
	s.has_wave = true
	s.wave = Wave{id = t.serial, worker = r.worker, join = r.join, n = r.n, c = r.c, dynamic_items = true}
	return true
}

@(private)
dynamic_issue :: proc "contextless" (s: ^Sched) -> (t: Ticket, ok: bool) {
	w := &s.wave
	if w.next >= w.n || s.live_n >= w.c {return {}, false}
	// Room for every item and the join before the first worker. It holds from then on.
	room := s.limit - s.used if s.used <= s.limit else 0
	if room < w.n - w.next + 1 {
		finish(s, .Step_Limit)
		return {}, false
	}
	s.used += 1
	t = Ticket{run_id = s.run_id, serial = s.used, step = w.worker, wave = w.id, item = w.next}
	w.next += 1
	add_live(s, t)
	return t, true
}

@(private)
dynamic_settled :: proc "contextless" (s: ^Sched, t: Ticket) {
	w := &s.wave
	remove_live(s, t)
	w.done += 1
	if w.done == w.n {
		s.has_ready, s.ready = true, w.join
		s.has_wave = false
		s.joins += 1
	}
}
```

Two added lines in `machine.odin`: in `sched_issue`, directly after `w := &s.wave`,
`if w.dynamic_items {return dynamic_issue(s)}`; in `sched_settle_success`, directly after `w := &s.wave` and
**before** `w.status[t.item]`, `if w.dynamic_items {dynamic_settled(s, t); return true}`. The second position matters:
item 8 is outside `status`.

`plan_route` returns `n = 0` for a dynamic source, because `n_items` is 0. The existing guard in
`sched_settle_success` then ends the run as `Internal`. So a runner without this feature fails closed.

After a crash a reserved worker keeps its ticket and gets a new attempt (`replacement_wave`), so `next`,
`done` and `used` do not change. The recovery rules per kind stay: commands marked `repeatable`, sleep and
data repeat; a dispatched agent ends the run as `ambiguous`.

## 8. State

`Header` gains `dynamic_items: bool`. `header_valid` adds `(!h.dynamic_items || h.commands)`. `create` also
requires `header.dynamic_items == fr.plan_dynamic(plan)`.

```odin
// lifetime: spans index Workspace.text (items) and Workspace.arena (results); both live in
// the same Workspace value and are copied with it.
Dynamic_Wave :: struct {
	on:      bool,
	refusal: fr.Items_Refusal, // why the last settlement was turned into a failure
	n:       u32,
	used:    u32, // bytes of arena
	joined:  u32, // bytes of the join text so far, brackets included
	items:   [fr.MAX_DYNAMIC_ITEMS]fr.Span,
	results: [fr.MAX_DYNAMIC_ITEMS]fr.Span,
}
```

`Workspace` gains `dyn: Dynamic_Wave` and `arena: [fr.MAX_JOINED_BYTES]u8`. By hand count it grows from about
253 KB to about 454 KB. The assert `<= 512*1024` stays and the compiler decides. The raw results always fit the
arena, because their escaped form must fit the join text of the same size.

**`settle`**, for `Success`, after `text` is known and before `r.event.outcome = outcome`:

```odin
refused: fr.Items_Refusal
if outcome == .Success && s.header.dynamic_items {
	refused = dynamic_check(s, plan, t, transmute([]u8)text)
	if refused != .None {outcome = .Failed}
}
```

`dynamic_check` changes only `s.dyn`:

* Dynamic source with `t.wave == 0`: `items_find` into `s.dyn.items`, and `s.dyn.n`. It does not change `text`,
  which may be `s.text` itself for a pass step.
* Live dynamic wave (`s.dyn.on`): the join text grows by `escaped_size + 2`, plus 1 if a result is already in.
  Over `MAX_JOINED_BYTES`: `Join_Size`. Otherwise `joined` is updated.
* Anything else: `None`.

The failure branch uses `keeps_evidence(plan, s.header, t.step)` in place of the trait test. After `freeze` it
sets `s.dyn.refusal = refused`. `freeze` itself sets `s.dyn = {}`.

The success branch:

* `r.route = fr.plan_route(…)`; for a dynamic source also `r.route.n = s.dyn.n`, and `sched_open_dynamic` is
  called instead of `sched_settle_success`.
* The check `len(bytes) > MAX_TEXT_BYTES || t.item >= n` stays and is right for both forms.
* After `close_entry`, a dynamic source copies `bytes` into `s.text` (`copy` allows overlap), then calls
  `items_decode`, then sets `source_step`, `slots = {}`, `input = {}`, `dyn.on = true`, `dyn.used = 0` and
  `dyn.joined = 2`. With `n == 0` it writes `[]` into `s.text`, sets `s.input` to its reference and clears `dyn`.
  The hash of the source result is taken before this, as today.
* A dynamic worker appends its bytes to `arena` and stores the span at `results[t.item]`. When `joins` rose,
  `dynamic_join` writes the results in index order with the escapes of `join_items`, checks that the length is
  exactly `dyn.joined`, sets `s.input` and clears `dyn`. It returns false on a mismatch.

`input_for` gets one line for `t.wave != 0`: with `s.dyn.on` the text is
`string(s.text[span.off:][:span.len])` of `items[t.item]`. `worker_slot` uses `item_limit(h)` for `fr.MAX_ITEMS`.

```odin
keeps_evidence :: proc(plan: ^fr.Plan, h: Header, step: u32) -> bool {
	if !h.commands {return false}
	if fr.kind_traits(fr.plan_node_kind(plan, step)).evidence {return true}
	return h.dynamic_items && (fr.plan_dynamic_source(plan, step) || fr.plan_dynamic_worker(plan, step))
}
```

It replaces the trait test in `check_command`, `settle` and `record_payload`. In `check_command` and `settle` this
adds the `h.commands` condition. That changes nothing: a kind with the evidence trait is versioned, and
`create` ties versioned plans to `header.commands`.

`Plan.versioned` also counts dynamic edges. So `plan_versioned` is true for a plan of old kinds only, and
every existing refusal of versioned runs (monitored, prompt, window, typed HTTP, catalog, profile, rerun,
derived, maintenance) covers this feature without an edit.

## 9. Stored format

**Journal.** `HEADER_VERSION_DYNAMIC :: 5` under `NOKORUN1` means `commands` and `dynamic_items`. The frame size,
record body, tags, seal and hash chain do not change. A route already stores `n` in four bytes and a ticket
stores `item` in four. No item is written: the source result blob is the only copy.

Structural checks change only for this header, through `rs.item_limit(header)`:

| Place | Now | Version 5 |
|---|---|---|
| `canonical_key` | `t.item < 8` | `t.item < 254` |
| `canonical_record_slots`, Fanout | `1 <= n <= 8`, `1 <= c <= 2`, `c <= n` | `n <= 254`, `1 <= c <= 2` |
| `ticket_shape_ok` | `t.item < 8` | `t.item < 254` |

Replay with the plan is the exact check: it derives `n` and compares the whole record.

**Binding.** Reading the base shows why a new pair is needed. `execute.odin` calls `st.inspect` before it compiles
the source. A base binary that accepted the binding would therefore meet item 8 or `n = 0` first and
report `corrupt_validate`, which wrongly tells the user that the store is damaged. The candidates:

| Binding bytes | The base binary answers |
|---|---|
| `NOKOPLN1` + `NOKORUN2` header (a command run) | Accepts, then `corrupt_validate` from the journal |
| `NOKOPLN2`, `NOKOPLN3` or a new magic | `corrupt_validate` |
| **`NOKOHST2` + `NOKORUN2` header, plan policy** | **`policy_validate`**, exit 1, before the journal |

`NOKOHST2` is the legacy model binding. It was never written with a version-two header: `execute.odin` refuses
`pause_uncertain` together with a model manifest. The base classifies the pair as a legacy binding, computes
the legacy policy digest, finds a plan digest and returns `.Policy` from `verify_binding`. The code before N02
(`87ed07e`) takes the same path. Older session maintenance keeps such a run and counts it as failed to load.

* **Write.** `build_binding_command` clears both flags in the embedded header and uses `BINDING_MAGIC_V2` when
  `header.dynamic_items`, else `BINDING_MAGIC_PLAN`. The policy digest is the ordinary
  `plan_policy_digest(.Ordinary, …)`, with the instance pin.
* **Classify.** `binding_class`: `BINDING_MAGIC_V2` with `NOKORUN2` at bytes 8 to 15 is `(.Ordinary, .Plan_1)`. With
  `NOKORUN1` it stays `(.Model, .Legacy)`.
* **Read.** `decode_binding_contract`: `BINDING_MAGIC_V2` with contract `V2` sets both flags and contract `V1`.
* `session_pair_valid_contract` checks a legacy policy, so it returns invalid when `h.dynamic_items`. This keeps
  `version_two_never_pairs_with_model_or_profile_bindings` true.

No other decoder changes. `decode_header`, `decode_image_header` and `decode_binding_envelope` already refuse
`commands`, and version 5 always sets it.

## 10. Host

**Refusals.** `advance` is the only place that commits a completion. After the clock-loss block, the call of
`rs.prepare` is followed by one line, `restate_refusal(s, sample_use, &command, &decision)`:

```odin
// A success whose items or join size break a rule was prepared as a failure without
// evidence. Propose it again as that failure, so the record names the reason. The payload
// is constant storage. The second proposal samples nothing, so a stop decides the same way.
@(private)
restate_refusal :: proc(s: ^Session, sample: rs.Sample, command: ^rs.Command, decision: ^rs.Decision) {
	if decision.status != .Prepared || command.event.op != .Complete || command.event.outcome != .Success ||
	   decision.record.event.outcome != .Failed {return}
	why := rs.items_refusal(s.scratch)
	if why == .None {return}
	command^ = {event = {op = .Complete, key = command.event.key, outcome = .Failed}, payload = transmute([]u8)fr.items_failure(why)}
	decision^ = rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample, command^, s.scratch)
}
```

This covers pool kinds and the kinds the coordinator completes itself (literal, pass), because both end in
`advance`. From there the evidence takes the path of a failed data step: `record_payload`, `stage_result`,
`validate_append`. If the process dies before the append, resume computes the same refusal.

**Report.** `Command_Failure` gains `fanout: bool`. In `fill_command_failures`, before `step_failure_text`: when
`s.header.dynamic_items && fr.items_failure_known(buf[:n])`, copy the text whole and set `fanout`. In
`render_failures` the row belongs to `commandFailures` only when `row.kind == .Command && !row.fanout`. So
the user sees it under `stepFailures`, also when the source is a command.

**Gather.** `Data_Slot.items` becomes `[fr.MAX_DYNAMIC_ITEMS]string` and the slot gains `decoded: [fr.MAX_RESULT_BYTES]u8`.
In `join_source`, a dynamic source skips the plan items. After the source result is read, `dynamic_join_items(slot,
pointer)` copies it to `decoded`, runs `items_find` and `items_decode` there and fills `items`. `slot.source` stays
unchanged, because the receipt check needs the original text. A refusal returns false; it cannot happen for a
wave that settled. `ds.Join_Source` does not change.

**Create and reopen.** `execute.odin`: the header literal gains `dynamic_items = fr.plan_dynamic(plan)`; the reopen
test gains `|| header.dynamic_items != fr.plan_dynamic(plan)`. Consent does not change: an agent or command worker
needs the grants it needs today, once for the run and not per item.

**Admission.** Only `planhost.run_caps` sets `dynamic_items = true`. That covers the durable run and `workflow
validate`. `local_caps`, `definition_caps`, `review_caps`, `runtime_caps` and hand-written capability literals
leave it false, so the storeless run, catalog, review, call-step, events, editor and console inventory refuse with
`Admission Denied Dynamic_Items`.

## 11. Ownership, limits and cost

| Memory | Owner | Lifetime |
|---|---|---|
| Pointer text | `flowplan.Plan`; lowered copy in the pool of `fr.Plan` | Until the plan is released, after the pool is joined |
| Item texts | `Workspace.text` of the current head | Until the join text replaces them. `dispatch_one` copies the input into `s.input_copy` before anything moves the head |
| Worker results | `Workspace.arena` | Same workspace |
| Gather items | `Data_Slot.decoded` | Until the job is joined; zeroed by `data_prepare` and `step_hosts_release` |
| Refusal text | Constant | Program |

No thread, lock, allocation, handle or callback is added. The one new borrowed pointer is `Data_Slot.items`,
which must get the comment `// lifetime: into decoded of the same slot, or owned by s.plan`. A `Data_Slot` is heap
storage and never moves.

Cost. `items_find` is linear in at most 64 KiB, runs once per proposal of the source and decodes each item
twice. `prepare` copies one workspace per transition, now about 454 KB instead of 253 KB, for every run. A full
wave has 1 + 3 * 256 = 769 revisions, so this is some hundred megabytes of copying over the run, next to
two durable appends per worker. `dispatch_one` already rereads the journal before each start. That is quadratic
in the number of issues and unchanged; 256 issues were possible before with cycles.

## 12. Failure paths

| Event | Result |
|---|---|
| Result is not JSON, wrong pointer, not an array, over 254 items, bad item | Source `Failed`, evidence, run `failed`, no worker |
| Budget below items + join | `step_limit` at the first reserve, no worker started |
| Empty array | Join runs with `[]` |
| One worker fails | Run `failed`; a live sibling is `uncertain` or `unlaunched` as today |
| Join text over 196,633 bytes | The worker that crosses the limit fails with `join_size` |
| Crash before the source commit | Source is recovered by its own kind's rule |
| Crash in the wave | Same items from the stored result; reserved workers restart; dispatched ones by kind |
| Source blob missing or changed | `missing_result` or `bad_result`, as for every blob |
| Cancel or deadline in the wave | Stop wins, no further item is issued |
| Older binary | `policy_validate`, no write |

## 13. Lean and Quint

**Lean**, new `odin/flowrun/proofs/DynamicWave.lean`, for invariants 1 to 3. The budget subtraction is easy to get
wrong by one. No `sorry`, no axiom.

```lean
namespace DynamicWave

structure W where
  n : Nat
  c : Nat
  next : Nat
  done : Nat
  live : Nat
  used : Nat
  limit : Nat

def Inv (w : W) : Prop :=
  w.done + w.live = w.next ∧ w.next ≤ w.n ∧ w.live ≤ w.c ∧ w.used + (w.n - w.next) + 1 ≤ w.limit

/-- The guard of dynamic_issue: `limit - used >= n - next + 1` with `used <= limit`. -/
def Room (w : W) : Prop := w.used ≤ w.limit ∧ w.n - w.next + 1 ≤ w.limit - w.used

inductive Step : W → W → Prop
  | issue (w : W) : w.next < w.n → w.live < w.c →
      Step w { w with next := w.next + 1, live := w.live + 1, used := w.used + 1 }
  | settle (w : W) : 0 < w.live → Step w { w with done := w.done + 1, live := w.live - 1 }

theorem opened (n c used limit : Nat) (h : Room ⟨n, c, 0, 0, 0, used, limit⟩) :
    Inv ⟨n, c, 0, 0, 0, used, limit⟩ := by
  simp only [Room, Inv] at *
  omega

theorem kept {a b : W} (h : Inv a) (s : Step a b) : Inv b := by
  cases s <;> simp only [Inv] at * <;> omega

/-- After the first issue the room guard never fails again. -/
theorem room (w : W) (h : Inv w) : Room w := by
  simp only [Room, Inv] at *
  omega

/-- The join can run, exactly when every item is issued and none is live. -/
theorem joined (w : W) (h : Inv w) (d : w.done = w.n) :
    w.live = 0 ∧ w.next = w.n ∧ w.used + 1 ≤ w.limit := by
  simp only [Inv] at h
  omega

/-- An unfinished wave always has a live worker or can issue one. -/
theorem progress (w : W) (h : Inv w) (hc : 0 < w.c) (d : w.done < w.n) :
    0 < w.live ∨ (w.next < w.n ∧ w.live < w.c) := by
  simp only [Inv] at h
  omega

end DynamicWave
```

**Quint**, new `odin/runstate/dynamic_wave.qnt`, module `dynamic_wave`, because crash, stop and out-of-order replies
interleave. State:

`n (-1 before the source commits), conc, limit, used, next, done:Set[int], live: int -> {phase, attempt},
high, rev, cause, joinReady, joins, first:List[int] (item order of first issues), wave workers started`

The items are the numbers `0..n-1`. The source is a literal whose JSON has `n` items, or is bad.

| Action | Guard and effect |
|---|---|
| `init` | Choose `n` in 0..4 or bad, `conc` in 1..2, `limit` in 2..7. The source is dispatched: `rev = 3, used = 1, high = 1` |
| `source` | Bad: `cause = 2`. Else open the wave; `n = 0` makes the join ready |
| `reserve` | Wave open: room check, else `cause = 3`; issue `next`. Join ready: issue the join |
| `dispatch(i)`, `complete(i)`, `fail(i)` | Any live item, so replies come in any order |
| `cancel`, `deadline` | Any time before a terminal cause: 5, 4 |
| `crash`, `recover` | The process state is lost. Recovery gives every live ticket a new attempt; the kind is repeatable |
| `finish` | The join completes: `cause = 1` |

Invariants over the state: `issuedOnce` (`first` is `0,1,…,next-1`), `slots` (`live.size() <= conc`),
`budget` (a wave with `next > 0` has `used + (n-next) + 1 <= limit`), `joinAfterAll` (`joins = 1` implies
`done = 0..n-1`), `joinOnce` (`joins <= 1`), `noWorkerOnBadItems`, `stopsAreFinal` (no attempt after a stop).
`safe` is their conjunction.

Runs, each ending in `_run`: `empty`, `one`, `serial_three`, `slot_reuse` (item 0 slow, 1 and 2 finish first),
`reverse_reply`, `exact_budget` (`limit = n + 2`), `short_budget` (`limit = n + 1`, no worker), `bad_items`,
`fail_sibling_live`, `crash_reserved`, `crash_two_dispatched`, `cancel_in_wave`, `deadline_in_wave`,
`cancel_beats_recover`.

`odin/runstate/dynamic_replay/main.odin`, in the form of `odin/runhost/data_replay/main.odin`, compiles a real plan
(literal source with the JSON, data worker, pass join), uses `rs.create` and `rs.prepare` for every action
and compares every state field after each step. It owns no transition rule. It must
print an error and exit 1 when no trace was replayed. The join size limit is not in the model: it needs at
least nine results, and `the_join_limit_is_exact` covers it.

## 14. Files

| New | Content |
|---|---|
| `odin/flowplan/dynamic.odin`, `dynamic_test.odin` | Grammar, ownership, admission, accessor |
| `odin/flowrun/dynamic.odin`, `dynamic_sched.odin`, `dynamic_test.odin` | Items, scheduler |
| `odin/flowrun/proofs/DynamicWave.lean` | Section 13 |
| `odin/runstate/dynamic.odin`, `dynamic_test.odin`, `dynamic_wave.qnt`, `dynamic_replay/main.odin` | State, model |
| `odin/runstore/dynamic_test.odin` | Header 5 and bounds |
| `odin/runhost/dynamic_host_darwin.odin`, `dynamic_test.odin` | Refusal, gather items, binding tests |
| `odin/flowplan/local/dynamic_test.odin`, `odin/sessiondiff/dynamic_test.odin` | Lowering, fold |
| `tests/dynamic_fanout/{check,names,mutations}.py` | Black box checks, focused names, controls |

| Changed | Lines |
|---|---|
| `flowplan/schema.odin` | One branch in `schema_edge` |
| `flowplan/graph.odin` | Three fields, one branch in `group_edges`, one condition in `check_question` |
| `flowplan/inspect.odin`, `plan.odin`, `diagnostic.odin` | View field, capability, two calls, denial, names |
| `flowplan/local/view.odin` | One branch at the owner lookup, one in `.Fanout`, the count, one assert |
| `flowrun/plan.odin`, `machine.odin` | Fields; two lines |
| `runstate/{admission,journal,transition,command_step}.odin` | Section 8 |
| `runstore/{codec,image}.odin`, `sessiondiff/fold.odin` | Section 9 |
| `runhost/{pure,binding_plan,session_read_darwin,execute,coordinator,command_host_darwin,data_host_darwin,types,report}.odin` | Sections 9, 10 |
| `planhost/planhost.odin`, `mise.toml` | One line; the task |

## 15. Implementation instructions

In this phase only `odin check … -vet`, the type check script and the safety checker may run. After each step
run `odin check` on the packages you touched.

1. Read `noko-command-steps.md` sections 6 to 8, `noko-data-steps.md` sections 4 and 8, the safety `SKILL.md`, and
   `GUIDE.md` sections 2, 4, 5 and 6.
2. `flowrun/dynamic.odin` from section 5. `items_failure` is an exhaustive switch over constant strings.
   `items_failure_known` loops over the enum and compares whole texts.
3. `flowrun/plan.odin`: the fields of section 6 and their accessors (put the accessors into `dynamic.odin`).
   `flowrun/dynamic_sched.odin` and the two lines in `machine.odin`, exactly as in section 7.
4. `flowplan/dynamic.odin`:
   * `schema_dynamic`: `fields(s, decl, {"itemsFrom","concurrency","writeOwnership"}, 1, &f)`. Copy the three
     values out of `f` before `f` is reused for `mode`. `itemsFrom` must be `.Text` (`Wrong_Type`), at most 1024
     bytes, empty or starting with `/`, at most 64 `/`, no NUL, and every `~` followed by `0` or `1`
     (`Invalid_Value`). `concurrency`, if present, is `positive(s, v, 2)`. `mode` is a `choice` of the two names.
   * `dynamic_edge`: sets the three edge fields and `concurrency` (1 when absent). Test each token for 0 before
     use: token 0 is the root object.
   * `check_dynamic`: the table of section 4. It uses `b.graph` and `b.access`.
5. `schema_edge`: after `wave := f.values[3]`:
   `if s.commands && s.tape[wave].kind == .Object && lookup_member(s,wave,"itemsFrom") != 0 {return schema_dynamic(s,wave)}`.
6. `group_edges`: after `decl := …`:
   `if lookup_member(s,decl,"itemsFrom") != 0 {dynamic_edge(s,edge,decl); continue}`. This must come before the
   loop over `items`: with `items == 0` that loop would walk the root object.
   `check_question`: `if edge.window || edge.dynamic_items`.
7. `plan.odin`: `lower` ends with `if d := check_data(p,b); d.code != .None {return d}` and `return check_dynamic(b)`.
   `admit` ends with `return admit_dynamic(b,caps)`. `diagnostic.odin`: the bound becomes `Denial.Dynamic_Items`;
   `safe_field` gains one line with `"itemsFrom","writeOwnership","mode"`. `inspect.odin`: the view field.
8. `local/view.odin`: at the worker's owner lookup set `row.dynamic_worker = e.dynamic_items`. In `.Fanout`, before
   the window branch: when `e.dynamic_items`, check `e.wave`, `e.items == 0`, `e.join < s.steps` and concurrency 1..2, put
   the pointer into the pool, set `succ, b, conc, dynamic_source, items_from`, add 1 to `p.dynamics`, `break`. After
   the loop that counts kinds: `p.versioned += p.dynamics`. Assert `fr.MAX_DYNAMIC_ITEMS + 2 == fr.MAX_BUDGET`.
9. `runstate`: header, `create`, `item_limit`, `keeps_evidence`, `Dynamic_Wave`, then `settle`, `input_for`, `freeze` as in
   section 8. Keep the static branches of `settle` and `join_items` as they are. Correct the comment of
   `Header.commands`: it also covers header version 5.
10. `runstore/codec.odin`: the version constant; `encode_header` writes 5 when `h.dynamic_items`, after the
    `h.commands` line; `decode_header_row` gets one `case`. `image.odin`: the two bounds of section 9. The Fanout
    test keeps `r.c > r.n` and `r.n == 0` as refusals when `!header.dynamic_items`. `sessiondiff/fold.odin`: `rs.item_limit(f.header)`.
11. `runhost` bindings: `binding_class`, `build_binding_command`, `decode_binding_contract`,
    `session_pair_valid_contract` as in section 9. Keep the text `plain, boot, fingerprint, .V2)` on one line: control
    M8 of `tests/command_steps/mutations.py` edits it.
12. `runhost/dynamic_host_darwin.odin` and the lines of section 10 in `coordinator.odin`, `command_host_darwin.odin`,
    `types.odin`, `report.odin`, `data_host_darwin.odin`, `execute.odin`. In `coordinator.odin` `decision` is already a variable.
13. `planhost.odin`: `caps.dynamic_items = true` in `run_caps`.
14. Search `odin`, `tests` and `scripts` for positional literals of `Edge_View`, `Graph_Edge`, `Header`, `Route` and `Wave`,
    for tests that pin `Denial`, diagnostics or `fanoutDecl` members, and for mutation controls whose original text you
    changed. Repair them in place without weakening them.
15. Write the tests of section 16, the model, the replay, the proof, the scripts and the mise task. Append
    `"verify:dynamic-fanout"` to the end of `depends` in `[tasks.test]`. Put the task after `[tasks."verify:data-steps"]`.
16. Run the safety checker with `--base 9b6f091c003b09ae7ef76bc98b7a0dd85127aa21` and the type check script. Write
    `implementation.md` in the notes directory. List every test, model and proof as **NOT RUN**.

## 16. Acceptance tests

Expected values are typed by hand or computed in Python from the plan's items. They never come from product code.

### 16.1 Unit tests

| Package | Test | Must show |
|---|---|---|
| flowplan | `items_from_is_a_plan_two_member` | Accepted under `noko-plan-2`; unknown under both older formats; with `items`, `window` or `question` refused; default concurrency 1; 0 and 3 refused |
| flowplan | `item_pointers_are_checked_at_compile_time` | `""`, `/a~0b~1c` pass; `a`, `/a~`, `/a~2`, 1025 bytes, 65 segments, a number and `{"param":"p"}` fail |
| flowplan | `two_writers_need_a_shared_workspace` | Every cell of the table in section 4, with an inherited `read-only` agent |
| flowplan | `dynamic_items_need_their_capability` | Default capabilities give `Denied Dynamic_Items`; a static wave is still admitted |
| flowplan/local | `a_dynamic_edge_lowers_without_items` | `n_items == 0`, pointer text, `versioned == 1` for a plan of literal and pass only |
| flowrun | `items_are_read_as_written_by_hand` | The vectors below |
| flowrun | `item_refusals_name_their_rule` | One input per refusal; 254 pass, 255 fail; 4096 bytes pass, 4097 fail; 65,536 and 65,537 |
| flowrun | `decoding_in_place_equals_decoding_apart` | `items_decode` against `item_text` into a separate buffer, for every escape form |
| flowrun | `a_free_slot_takes_the_next_item` | `n=4, c=2`: settle item 1 first; next ticket is item 2 while item 0 is live |
| flowrun | `the_whole_wave_must_fit_the_budget` | `limit = n+2` runs to the join; `n+1` ends `Step_Limit` with `used == 1` |
| flowrun | `an_empty_wave_readies_the_join` | Join ticket has serial 2 and wave 0 |
| flowrun | `the_old_settle_refuses_a_dynamic_route` | `sched_settle_success` with `n = 0` ends `Internal` |
| runstate | `the_join_is_in_item_order` | Results settled 2, 0, 1 give `["r0","r1","r2"]` |
| runstate | `bad_items_fail_the_source` | No route, no `issued`, refusal set; the same command replays to the same record |
| runstate | `the_join_limit_is_exact` | Results whose join is 196,633 bytes pass (eight results of 4096 control bytes: 1 + 8 * 24578 + 7 + 1); a ninth result is `Join_Size` |
| runstate | `a_pass_source_keeps_its_result_hash` | Source text in `s.text` is decoded only after hashing |
| runstate | `the_dynamic_flag_follows_the_plan` | All four combinations at `create`; `dynamic_items` without `commands` is invalid |
| runstore | `header_five_round_trips_and_old_headers_do_not_move` | Bytes 8 to 9 are 5; versions 1, 2 and 4 equal vectors hashed in the test with `core:crypto` |
| runstore | `wide_items_need_header_five` | Item 8, 253, 254 and `n` 0, 9, 254, 255 under versions 4 and 5 |
| sessiondiff | `the_fold_takes_wide_items_only_under_header_five` | Item 8 |
| runhost | `the_dynamic_binding_is_the_model_magic_with_the_version_two_header` | Round trip; class; `V1` stays a model binding; `NOKOHST3` + `V2` unchanged |
| runhost | `a_dynamic_binding_never_pairs_as_legacy` | `session_pair_valid` is false |
| runhost | `gather_items_come_from_the_stored_result` | Order and text for a batch result; source text unchanged |
| runhost | `other_run_modes_refuse_dynamic_items` | `versioned_request_ok` false for each mode |

Vector for `items_find` and `items_decode`, pointer `/x~1y/1`:

```
{"x/y":[0, ["a\n\u00e9", {"k" : [1, "p q\u0041"]}, 1.0e5, "\ud83d\ude00", true]]}
```

gives five texts: `a`, newline, `é` (4 bytes); `{"k":[1,"p q\u0041"]}`; `1.0e5`; `😀` (4 bytes); `true`.
`{"a":[1],"a":[2]}` with `/a` gives `2`. `/01`, `/-` and `/2` on an array of two are `Missing`.

### 16.2 `tests/dynamic_fanout/check.py`

It loads `tests/command_steps/check.py` as `tests/data_steps/check.py` does: private HOME and store, no provider, no network.
Modes: `process BINARY SCRATCH`, `records DRIVER SCRATCH`, `noko NOKO SCRATCH`, `case NAME BINARY SCRATCH`.
`BASE_COMMIT = "9b6f091c003b09ae7ef76bc98b7a0dd85127aa21"`; `OLD_COMMIT` is the one of the command checks.

| Case | Expectation |
|---|---|
| `values` | Literal `{"items":["a","b"]}` (the Rust vector), pass worker, pass join: a stored result is `["a","b"]`; revision 13 = 1 + 3 * 4 |
| `forms` | The vector of 16.1 through pass; join computed in Python with `\u00XX` for control bytes |
| `empty` | `[]`: two receipts, result `[]` |
| `full` | 254 numbers: succeeded, 256 receipts, revision 769, join computed in Python. 255: failed, `items_count`, one receipt |
| `budget` | 3 items with `maxIssues` 5 succeed; with 4 the run ends `step_limit` with one receipt |
| `order` | Command worker, concurrency 2, `shared-workspace`: the first item sleeps one second. The join is still in item order |
| `gather` | `noko/array-batch` of `{id:a..e}` by 2, `itemsFrom:"/items"`, pass worker, gather: all five items in order. The Python code writes the expected object |
| `source_kinds` | Data, command and pass-after-join as source |
| `refusals` | Each reason of section 5: `stepFailures` has exactly the fixed object in `run`, `status` and `resume`; a marker in the result appears nowhere in the output; a command source is not listed under `commandFailures` |
| `agent_grant` | A dynamic agent worker without a grant is `denied`, and no store file exists |
| `crash` | Driver cuts `after_reserve`, `after_dispatch`, `after_result_sync`, `after_receipt_commit` at the source, the first, a middle and the last worker, and the join, with data workers: `resume` without options gives the same join as an uncut run |
| `crash_command` | A dispatched command worker without `repeatable` ends `ambiguous`; its item runs once |
| `cancel` | Sleep workers: cancel ends the run and no further receipt appears |
| `reads` | `session` status, list and diff read a finished run with 9 items |
| `surfaces` (noko) | `workflow validate` accepts; a run without `--store`, `--durable-window` and catalog registration refuse and leave no file |

`records`:

1. Build the drivers of both older commits as `tests/data_steps/check.py` does.
2. The new driver writes a wave with 9 items and stops at `after_dispatch` of item 8. Binding bytes 0 to 15 are
   `NOKOHST2NOKORUN2`; journal bytes 0 to 9 are `NOKORUN1` and `05 00`.
3. Both older drivers answer `status` and `resume` with exit 1 and `policy_validate`. The store is unchanged, byte
   for byte.
4. The base driver writes three stores: static fan-out with pass workers, a data plan with gather, and a crashed data
   step. The new driver's `status` equals the base's output and changes no byte. It resumes the third to success.
   The journal version there is still 1, 4 and 4.

### 16.3 Mutation controls

`tests/dynamic_fanout/mutations.py` reuses the staging of the command controls, also copies `tests/data_steps` and
`tests/dynamic_fanout`, and requires the unedited copy to pass first. The edited texts must occur once.

| Control | Edit | Caught by |
|---|---|---|
| M1 no room for the join | `dynamic_sched.odin`: `w.n - w.next + 1` to `w.n - w.next` | `the_whole_wave_must_fit_the_budget` |
| M2 join in arrival order | `runstate/dynamic.odin`: a worker's span is stored at `results[s.scheduler.wave.done - 1]` instead of `results[t.item]` | `the_join_is_in_item_order` |
| M3 first repeated member wins | `flowrun/dynamic.odin`: stop at the first matching key | `items_are_read_as_written_by_hand` |
| M4 two writers without a statement | `flowplan/dynamic.odin`: drop the concurrency test for `Unstated` | `two_writers_need_a_shared_workspace` |
| M5 the reason quotes the result | `dynamic_host_darwin.odin`: payload `command.payload` instead of the constant | case `refusals` |
| M6 wide items under every header | `runstate/dynamic.odin` `item_limit` always 254 | `wide_items_need_header_five` |
| M7 the binding of a command run | `binding_plan.odin`: always `BINDING_MAGIC_PLAN` | `the_dynamic_binding_is_the_model_magic_with_the_version_two_header` |
| M8 gather uses the plan's items | `data_host_darwin.odin`: skip `dynamic_join_items` | case `gather` |
| M9 the model forgets the join | `dynamic_wave.qnt`: room without `+ 1` | `short_budget_run` |

M5 keeps the text valid evidence only if the result is a valid text of up to 4096 bytes; the case uses such a result.

### 16.4 `mise.toml`

```toml
[tasks."verify:dynamic-fanout"]
description = "Fan-out over items of a step result: pointer and item rules, ownership, budget and order proof, Quint wave with production replay, header version 5, refusal by older binaries, unchanged old stores, crash recovery, gather and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/flowplan --require odin/datastep --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/flowrun --require odin/flowgraph --forbid odin/flowplan --forbid odin/runstate --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/runstate --require odin/flowrun --forbid odin/flowplan --forbid odin/runhost --forbid odin/cmd
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in flowplan flowplan/local runstate sessiondiff; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:7 runstore:2 runhost:4; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/dynamic_fanout/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,runstate,flowrun -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
.raven/raven lean prove odin/flowrun/proofs/DynamicWave.lean
model=odin/runstate/dynamic_wave.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runstate/dynamic_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/dynamic_fanout/check.py records "$work/none/driver" "$scratch"
python -B tests/dynamic_fanout/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/dynamic_fanout/check.py process "$work/speed/driver" "$scratch"
fi
python -B tests/dynamic_fanout/check.py process "$check_noko" "$scratch"
python -B tests/dynamic_fanout/check.py noko "$check_noko" "$scratch"
python -B tests/dynamic_fanout/mutations.py "$scratch/mutations"
'''
```

`names.py` has the form of `tests/data_steps/names.py`, with the seven `flowrun`, two `runstore` and four `runhost`
names of section 16.1. The crash cases run only when the binary is the driver.

## 17. Left open on purpose

| Item | Why |
|---|---|
| `collect-all` and `collect-partial`, partial gather | A failed worker ends a run in every current record. Continuing after a failure needs new record rules and its own model |
| `contextFrom`, `itemVariable`, `includeStepOutputs` | They build JSON inputs for workers. A data step can already shape each item before the fan-out |
| `branches`, `dependencies`, `changeTracking` | Dependency graphs between items need another scheduler |
| `disjoint-paths` | Nothing can enforce the paths here. Rust checks them against observed changes |
| `isolated-workspace` | Rust refuses it too |
| Concurrency above 2, results above 4096 bytes per worker | Engine limits outside this slice |
| Fan-out to other workflows, generated workflows (`dynamic.rs`) | N30 |
| Dynamic items without `--store`, in a window run, in rerun | Those modes refuse; rerun already refuses every versioned run |
| The ownership rule for static waves | It would refuse plans that run today |

Gekko gaps: none.

## 18. What was and was not checked

Read: the Rust and Odin sources named above, at the two commits.

Derived by hand, for the compiler or a test to confirm: the sizes of `Graph` and `Workspace`, and the answer
`policy_validate` of both older binaries (from `verify_binding` and `binding_policy_rule`).

Not run: every build, test, model, proof and program. The Lean text in section 13 has not been checked by Lean.

Most likely to need attention in the first real run:

1. `size_of(Workspace)` against its assert, and tests that hold a workspace on the stack.
2. `omega` in `kept` after `simp only`: the record updates may need `dsimp only` first.
3. Other slices that add a header version. Version 5 and the pair `NOKOHST2` + `NOKORUN2` belong to this slice.
