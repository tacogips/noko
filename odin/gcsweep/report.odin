// Turn observations and effective policies into one report. Nothing here
// removes anything, and preview and apply differ only where Rust differs.
package gcsweep

import "core:mem"

MAX_TARGETS :: 2

// Declared in the order in which one target emits them.
Warning :: enum u8 {
	Store_Root_Unsafe,
	Session_Store_Unsupported,
	Configuration_Unsupported,
	Logs_Unavailable,
	Generated_Unavailable,
}

@(rodata)
WARNING_CODES := [Warning]string {
	.Store_Root_Unsafe         = "storeRootUnsafe",
	.Session_Store_Unsupported = "sessionStoreUnsupported",
	.Configuration_Unsupported = "configurationUnsupported",
	.Logs_Unavailable          = "logsUnavailable",
	.Generated_Unavailable     = "generatedUnavailable",
}

Database :: enum u8 {
	Absent,
	// An entry is there, or its absence could not be established.
	Present_Or_Unknown,
}

Store :: struct {
	bound:         bool,
	database:      Database,
	database_path: string, // borrowed, empty when unbound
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
}

Target_Report :: struct {
	kind:            Kind,
	root:            string,
	results:         Category_Report,
	messages:        Category_Report,
	logs:            Category_Report,
	has_orphans:     bool,
	// The zero entry of an absent database in apply mode. Empty otherwise.
	reclaimed_database: string,
	warnings:        bit_set[Warning],
}

Summary :: struct {
	state:        State,
	follows:      bool,
	cap_achieved: bool,
}

Report :: struct {
	mode:                        Mode,
	targets:                     [MAX_TARGETS]Target_Report,
	count:                       int,
	skipped:                     [dynamic]string, // borrows the input paths
	results, messages:           Summary,
	logs:                        Summary,
	log_before, log_remaining:   u64,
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
evaluate_store :: proc(t: ^Target_Report, store: Store, pruning: bool, mode: Mode) {
	// Results keeps its active policy snapshot. Messages examined no store.
	t.results.has_policy = t.results.state == .Active
	switch {
	case !store.bound:
		if pruning {t.warnings += {.Configuration_Unsupported}}
	case store.database == .Present_Or_Unknown:
		if pruning {t.warnings += {.Session_Store_Unsupported}}
	case pruning:
		t.has_orphans = true
		if mode == .Apply {t.reclaimed_database = store.database_path}
	}
}

@(private)
evaluate_logs :: proc(t: ^Target_Report, input: Target_Input, now_ns: i128, allocator: mem.Allocator) {
	logs := &t.logs
	logs.has_policy = logs.state == .Active
	if logs.state != .Active {return}
	switch input.logs {
	case .Missing:
	case .Not_Observed, .Unavailable:
		t.warnings += {.Logs_Unavailable}
	case .Listed:
		result, ok := plan_logs(input.entries, logs.limits, now_ns, false, LOG_WORK_LIMIT, allocator)
		if !ok {
			t.warnings += {.Logs_Unavailable}
			return
		}
		logs.before, logs.remaining = result.before, result.remaining
		logs.protected = result.protected
		logs.has_cap = logs.limits.has_bytes
		logs.cap_achieved = !cap_exceeded(logs.limits, result.remaining)
	}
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
	report.mode = mode
	report.count = len(inputs)
	report.skipped.allocator = allocator
	defer if !ok {report_destroy(&report)}
	pruning := pruning_requested(inputs)
	store_failed, cap_missed := false, false
	for input, i in inputs {
		t := &report.targets[i]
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
			evaluate_store(t, store, pruning, mode)
			store_failed = t.warnings != {}
		}
		evaluate_logs(t, input, now_ns, allocator)
		if .Logs_Unavailable in t.warnings || (t.logs.has_cap && !t.logs.cap_achieved) {cap_missed = true}
		if t.logs.before > max(u64) - report.log_before || t.logs.remaining > max(u64) - report.log_remaining {
			return
		}
		report.log_before += t.logs.before
		report.log_remaining += t.logs.remaining
		if input.generated_failed {
			t.warnings += {.Generated_Unavailable}
		} else {
			for path in input.aged {
				if _, err := append(&report.skipped, path); err != nil {return}
			}
		}
	}
	report.results = {state = state_of(summary.limits[.Results]), cap_achieved = !store_failed}
	report.messages = {
		state        = state_of(summary.limits[.Messages]),
		follows      = !summary.independent,
		cap_achieved = !store_failed,
	}
	report.logs = {state = state_of(summary.limits[.Logs]), cap_achieved = !cap_missed}
	return report, true
}
