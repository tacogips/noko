// Turn observations, deletion results and effective policies into one report.
// Nothing here removes anything.
package gcsweep

import "core:mem"

MAX_TARGETS :: 2

// Declared in the order in which one target emits them.
Warning :: enum u8 {
	Store_Root_Unsafe,
	Session_Store_Unsupported,
	Session_Store_Busy,
	Session_Store_Failed,
	Configuration_Unsupported,
	Logs_Unavailable,
	Generated_Unavailable,
}

@(rodata)
WARNING_CODES := [Warning]string {
	.Store_Root_Unsafe         = "storeRootUnsafe",
	.Session_Store_Unsupported = "sessionStoreUnsupported",
	.Session_Store_Busy        = "sessionStoreBusy",
	.Session_Store_Failed      = "sessionStoreFailed",
	.Configuration_Unsupported = "configurationUnsupported",
	.Logs_Unavailable          = "logsUnavailable",
	.Generated_Unavailable     = "generatedUnavailable",
}

Protected_Family :: struct {
	root:   string,
	reason: Reason,
}

Skipped_Artifact :: struct {
	session, path, reason: string,
}

// What one category of the session store held and what happened to it.
Category_Run :: struct {
	examined:                     bool,
	totals:                       Plan, // the plan before any deletion
	removed_count, removed_bytes: u64,
	remaining, pending, orphans:  u64,
	work_limit_reached:           bool,
	families:                     []Protected_Family, // sorted by root, at most 50
	protected_families:           u64, // planned protections only, as in Rust
	locked, changed:              u64, // refused at admission
}

Reclamation :: struct {
	present:                           bool,
	action, auto_vacuum:               string,
	before, after, reclaimed, reusable: u64,
}

Store_State :: enum u8 {
	Not_Run,
	Absent,
	Done,
	Unsupported,
	Busy,
	Failed,
}

// The outcome of one pass over the session store. The strings and slices are
// borrowed from the caller's allocator.
Store_Run :: struct {
	state:             Store_State,
	results, messages: Category_Run,
	followed_bytes:    u64, // message bytes removed with results
	reclamation:       Reclamation,
	skipped:           []Skipped_Artifact,
}

Log_Removal :: struct {
	count, bytes, changed, locked: u64,
}

Store :: struct {
	bound:         bool,
	database_path: string, // borrowed, empty when unbound
	run:           Store_Run,
}

Logs_State :: enum u8 {
	Not_Observed,
	Missing,
	Listed,
	Unavailable,
}

Target_Input :: struct {
	kind:             Kind,
	root:             string, // borrowed
	unsafe_root:      bool,
	logs:             Logs_State,
	entries:          []Log_Entry, // borrowed
	generated_failed: bool,
	aged:             []string, // borrowed relative paths, already ordered
	policy:           Policy,
	removal:          Log_Removal,
	// The log remover stopped on an error. `removal` still counts what it did.
	removal_failed:   bool,
}

Category_Report :: struct {
	state:              State,
	source:             Source,
	has_source:         bool,
	has_policy:         bool,
	limits:             Limits,
	before, remaining:  u64,
	has_cap:            bool,
	cap_achieved:       bool,
	work_limit_reached: bool,
	protected:          Counts,
	selected_count:     u64,
	removed_count:      u64,
	selected_bytes:     u64,
	removed_bytes:      u64,
	pending, orphans:   u64,
	families:           []Protected_Family, // borrowed from the store run
}

Target_Report :: struct {
	kind:            Kind,
	root:            string,
	results:         Category_Report,
	messages:        Category_Report,
	logs:            Category_Report,
	has_orphans:     bool,
	// The database that `reclamation` describes, empty when there is none.
	reclaimed_database: string,
	reclamation:        Reclamation,
	skipped:            []Skipped_Artifact,
	warnings:        bit_set[Warning],
}

Summary :: struct {
	state:        State,
	follows:      bool,
	cap_achieved: bool,
	// The counters below are meaningful only when the store was examined.
	examined:                              bool,
	selected, deleted, protected:          u64,
	before, remaining:                     u64,
	locked, changed, pending:              u64,
	work_limit_reached:                    bool,
}

Report :: struct {
	mode:                        Mode,
	targets:                     [MAX_TARGETS]Target_Report,
	count:                       int,
	skipped:                     [dynamic]string, // borrows the input paths
	results, messages:           Summary,
	logs:                        Summary,
	log_before, log_remaining:   u64,
	log_selected, log_removed:   u64,
}

report_destroy :: proc(r: ^Report) {
	delete(r.skipped)
	r^ = {}
}

report_failed :: proc(r: ^Report) -> bool {
	for t in r.targets[:r.count] {
		if t.warnings != {} {return true}
	}
	return false
}

@(private)
category_report :: proc(policy: Policy, category: Category) -> (out: Category_Report) {
	out.limits = policy.limits[category]
	out.state = state_of(out.limits)
	out.source = policy.source[category]
	out.has_source = true
	return
}

// The owner of the one shared session store is the first selected target.
pruning_requested :: proc(targets: []Target_Input) -> bool {
	for t in targets {
		if state_of(t.policy.limits[.Results]) == .Active {return true}
		if t.policy.independent && state_of(t.policy.limits[.Messages]) == .Active {return true}
	}
	return false
}

@(private)
fill_category :: proc(c: ^Category_Report, run: Category_Run) {
	if !run.examined {return}
	c.has_policy = c.state == .Active
	c.before = run.totals.before
	c.remaining = run.remaining
	c.selected_count = u64(run.totals.selected_count)
	c.selected_bytes = run.totals.selected_bytes
	c.removed_count, c.removed_bytes = run.removed_count, run.removed_bytes
	c.pending, c.orphans = run.pending, run.orphans
	c.work_limit_reached = run.totals.work_limit_reached || run.work_limit_reached
	c.protected = run.totals.protected
	c.protected[.Execution_Locked] += run.locked
	c.protected[.Changed_During_Admission] += run.changed
	c.families = run.families
	c.has_cap = c.limits.has_bytes
	c.cap_achieved = c.has_cap && run.remaining <= c.limits.bytes && run.pending == 0
}

@(private)
evaluate_store :: proc(t: ^Target_Report, store: Store, pruning: bool, mode: Mode, independent: bool) {
	// Results keeps its active policy snapshot even when no store was examined.
	t.results.has_policy = t.results.state == .Active
	if !store.bound {
		if pruning {t.warnings += {.Configuration_Unsupported}}
		return
	}
	run := store.run
	switch run.state {
	case .Not_Run:
	case .Absent:
		if !pruning {return}
		t.has_orphans = true
		if mode == .Apply {
			t.reclaimed_database = store.database_path
			t.reclamation = {present = true, action = "none", auto_vacuum = "unknown"}
		}
	case .Unsupported: t.warnings += {.Session_Store_Unsupported}
	case .Busy: t.warnings += {.Session_Store_Busy}
	case .Done, .Failed:
		if run.state == .Failed {t.warnings += {.Session_Store_Failed}}
		t.has_orphans = pruning
		fill_category(&t.results, run.results)
		fill_category(&t.messages, run.messages)
		if run.state == .Failed {
			t.results.cap_achieved = false
			t.messages.cap_achieved = false
		}
		// Messages that follow results report what left with them.
		// Messages with a policy of their own stay when results are removed.
		if mode == .Apply && !independent && !run.messages.examined && run.results.examined {
			t.messages.removed_count = run.results.removed_count
			t.messages.removed_bytes = run.followed_bytes
		}
		if run.reclamation.present {
			t.reclaimed_database = store.database_path
			t.reclamation = run.reclamation
		}
		t.skipped = run.skipped
	}
}

@(private)
evaluate_logs :: proc(t: ^Target_Report, input: Target_Input, mode: Mode, now_ns: i128, allocator: mem.Allocator) {
	logs := &t.logs
	logs.has_policy = logs.state == .Active
	if logs.state != .Active {return}
	switch input.logs {
	case .Missing:
	case .Not_Observed, .Unavailable:
		t.warnings += {.Logs_Unavailable}
	case .Listed:
		result, ok := plan_logs(input.entries, logs.limits, now_ns, true, LOG_WORK_LIMIT, allocator)
		if !ok {
			t.warnings += {.Logs_Unavailable}
			return
		}
		logs.before, logs.remaining = result.before, result.remaining
		logs.protected = result.protected
		logs.selected_count = u64(result.selected_count)
		logs.selected_bytes = result.selected_bytes
		logs.work_limit_reached = result.work_limit_reached
		if mode == .Apply {
			if input.removal.bytes > result.before {
				t.warnings += {.Logs_Unavailable}
				logs.remaining = result.before
				return
			}
			logs.remaining = result.before - input.removal.bytes
			logs.removed_count, logs.removed_bytes = input.removal.count, input.removal.bytes
			logs.protected[.Changed_During_Admission] += input.removal.changed
			logs.protected[.Execution_Locked] += input.removal.locked
			if input.removal_failed {t.warnings += {.Logs_Unavailable}}
		}
		logs.has_cap = logs.limits.has_bytes
		logs.cap_achieved = logs.has_cap && !cap_exceeded(logs.limits, logs.remaining)
	}
}

// Add examined outcomes to the display labels initialized by build.
@(private)
summarize :: proc(out: ^Summary, run: Category_Run, limits: Limits) {
	if !run.examined {return}
	out.examined = true
	out.selected = u64(run.totals.selected_count)
	out.deleted = run.removed_count
	out.protected = run.protected_families + run.locked + run.changed
	out.before = run.totals.before
	out.remaining = run.remaining
	out.locked, out.changed, out.pending = run.locked, run.changed, run.pending
	out.work_limit_reached = run.totals.work_limit_reached || run.work_limit_reached
	out.cap_achieved = out.cap_achieved && run.pending == 0 && (!limits.has_bytes || run.remaining <= limits.bytes)
}

// `summary` is the policy named by the top level fields: the project target,
// else the first target, else the scope default.
build :: proc(
	mode: Mode,
	inputs: []Target_Input,
	store: Store,
	summary: Policy,
	now_ns: i128,
	allocator := context.allocator,
) -> (report: Report, ok: bool) {
	if len(inputs) > MAX_TARGETS {return}
	// Built here and published once: a defer cannot take back a returned value.
	built: Report
	built.mode = mode
	built.count = len(inputs)
	built.skipped.allocator = allocator
	published := false
	defer if !published {report_destroy(&built)}
	pruning := pruning_requested(inputs)
	store_failed, cap_missed := false, false
	for input, i in inputs {
		t := &built.targets[i]
		t.kind, t.root = input.kind, input.root
		t.results = category_report(input.policy, .Results)
		t.messages = category_report(input.policy, .Messages)
		t.logs = category_report(input.policy, .Logs)
		if input.unsafe_root {
			t.warnings = {.Store_Root_Unsafe}
			t.logs.has_policy = t.logs.state == .Active
			if i == 0 {store_failed = true}
			if t.logs.state == .Active {cap_missed = true}
			continue
		}
		if i == 0 {
			evaluate_store(t, store, pruning, mode, input.policy.independent)
			store_failed = t.warnings != {}
		}
		evaluate_logs(t, input, mode, now_ns, allocator)
		if .Logs_Unavailable in t.warnings || (t.logs.has_cap && !t.logs.cap_achieved) {cap_missed = true}
		if t.logs.before > max(u64) - built.log_before || t.logs.remaining > max(u64) - built.log_remaining {
			return
		}
		built.log_before += t.logs.before
		built.log_remaining += t.logs.remaining
		built.log_selected += t.logs.selected_count
		built.log_removed += t.logs.removed_count
		if input.generated_failed {
			t.warnings += {.Generated_Unavailable}
		} else {
			for path in input.aged {
				if _, err := append(&built.skipped, path); err != nil {return}
			}
		}
	}
	built.results = {state = state_of(summary.limits[.Results]), cap_achieved = !store_failed}
	built.messages = {
		state        = state_of(summary.limits[.Messages]),
		follows      = !summary.independent,
		cap_achieved = !store_failed,
	}
	built.logs = {state = state_of(summary.limits[.Logs]), cap_achieved = !cap_missed}
	// Only the first target owns the shared store.
	if len(inputs) > 0 && store.bound && !inputs[0].unsafe_root {
		summarize(&built.results, store.run.results, inputs[0].policy.limits[.Results])
		summarize(&built.messages, store.run.messages, inputs[0].policy.limits[.Messages])
	}
	published = true
	return built, true
}
