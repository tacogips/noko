#+build darwin
package main

// `noko gc`: argument admission, environment selection, rendering and exit
// mapping. odin/gcsweep decides and odin/gcsweep/local reads. The command
// removes nothing in any mode. Exit 0 when every target completed, 2 for usage
// or invalid policy and 1 for a failed target, runtime or output.

import flowrun "../../flowrun"
import gs "../../gcsweep"
import gsl "../../gcsweep/local"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"

GC_USAGE :: "noko gc [--scope user|project|all] [--working-dir PATH] [--dry-run] [--output text|json]\n" +
	"       [--results-max-age-days N] [--results-max-total-bytes N]\n" +
	"       [--messages-max-age-days N] [--messages-max-total-bytes N]\n" +
	"       [--logs-max-age-days N] [--logs-max-total-bytes N]"

@(private = "file")
DATABASE_PARTS := [?]string{".noko", "nokoapp", "sessions", "runtime-message-log.sqlite"}

@(private = "file")
Gc_Options :: struct {
	scope:       gs.Scope,
	mode:        gs.Mode,
	json:        bool,
	help:        bool,
	working_dir: string, // borrowed from argv, empty for the current directory
	overrides:   gs.Overrides,
}

@(private = "file")
gc_parse :: proc(args: []string) -> (opts: Gc_Options, ok: bool) {
	opts.scope, opts.json = .All, true
	Flag :: enum {Scope, Working_Dir, Output, Results_Age, Results_Bytes, Messages_Age, Messages_Bytes, Logs_Age, Logs_Bytes}
	NAMES := [Flag]string {
		.Scope          = "--scope",
		.Working_Dir    = "--working-dir",
		.Output         = "--output",
		.Results_Age    = "--results-max-age-days",
		.Results_Bytes  = "--results-max-total-bytes",
		.Messages_Age   = "--messages-max-age-days",
		.Messages_Bytes = "--messages-max-total-bytes",
		.Logs_Age       = "--logs-max-age-days",
		.Logs_Bytes     = "--logs-max-total-bytes",
	}
	values: [Flag]string
	given: bit_set[Flag]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" {
			opts.help = true
			continue
		}
		if arg == "--dry-run" {
			opts.mode = .Preview
			continue
		}
		name, value := arg, ""
		eq := strings.index_byte(arg, '=')
		if eq >= 0 {name, value = arg[:eq], arg[eq + 1:]}
		flag: Flag
		known := false
		for candidate, f in NAMES {
			if name == candidate {flag, known = f, true}
		}
		if !known {return opts, false}
		if eq < 0 {
			i += 1
			if i >= len(args) || strings.has_prefix(args[i], "--") {return opts, false}
			value = args[i]
		}
		if len(value) == 0 {return opts, false}
		values[flag] = value
		given += {flag}
	}
	if opts.help {return opts, true}
	if .Scope in given {
		switch values[.Scope] {
		case "user": opts.scope = .User
		case "project": opts.scope = .Project
		case "all": opts.scope = .All
		case: return opts, false
		}
	}
	if .Output in given {
		switch values[.Output] {
		case "json": opts.json = true
		case "text": opts.json = false
		case: return opts, false
		}
	}
	opts.working_dir = values[.Working_Dir]
	Limit_Flags :: struct {
		age, bytes: Flag,
	}
	limit_flags := [gs.Category]Limit_Flags {
		.Results  = {.Results_Age, .Results_Bytes},
		.Messages = {.Messages_Age, .Messages_Bytes},
		.Logs     = {.Logs_Age, .Logs_Bytes},
	}
	for flags, category in limit_flags {
		if flags.age in given {
			opts.overrides[category].age = gs.parse_bounded(values[flags.age], gs.MIN_AGE_DAYS, gs.MAX_AGE_DAYS) or_return
		}
		if flags.bytes in given {
			opts.overrides[category].bytes = gs.parse_bounded(values[flags.bytes], gs.MIN_TOTAL_BYTES, gs.MAX_TOTAL_BYTES) or_return
		}
	}
	return opts, true
}

@(private = "file")
gc_env :: proc(name: cstring) -> (string, bool) {
	value := posix.getenv(name)
	if value == nil {return "", false}
	return string(value), true
}

@(private = "file")
gc_fail :: proc(code: int, why: string) -> int {
	_ = write_stderr("noko: error: gc: ")
	_ = write_stderr(why)
	_ = write_stderr("\n")
	return code
}

// Component containment, so a prefix lookalike is not inside.
@(private = "file")
gc_within :: proc(path, base: string) -> bool {
	if path == base || base == "/" {return true}
	return len(path) > len(base) && strings.has_prefix(path, base) && path[len(base)] == '/'
}

// A linked `.noko` is never read. It is admitted only when its own target is
// selected, which then reports the unsafe root and fails.
@(private = "file")
gc_config :: proc(base: string, root_selected: bool, allocator: mem.Allocator) -> (config: gs.Config, ok: bool) {
	data, state := gsl.read_config(base, allocator)
	defer delete(data, allocator)
	switch state {
	case .Absent: return {}, true
	case .Unsafe_Root: return {}, root_selected
	case .Unreadable: return {}, false
	case .Read:
	}
	return gs.decode_file(data, allocator)
}

// Rendering. Object keys are written in bytewise order.

@(private = "file")
gc_text :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': strings.write_string(b, "\\\"")
		case c == '\\': strings.write_string(b, "\\\\")
		case c == '\n': strings.write_string(b, "\\n")
		case c == '\r': strings.write_string(b, "\\r")
		case c == '\t': strings.write_string(b, "\\t")
		case c < 0x20:
			digits := "0123456789abcdef"
			strings.write_string(b, "\\u00")
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 15])
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
gc_number :: proc(b: ^strings.Builder, v: u64) {
	strings.write_u64(b, v)
}

@(private = "file")
gc_flag :: proc(b: ^strings.Builder, v: bool) {
	strings.write_string(b, "true" if v else "false")
}

@(private = "file")
gc_key :: proc(b: ^strings.Builder, key: string, first := false) {
	if !first {strings.write_byte(b, ',')}
	gc_text(b, key)
	strings.write_byte(b, ':')
}

@(private = "file")
gc_strings :: proc(b: ^strings.Builder, items: []string) {
	strings.write_byte(b, '[')
	for item, i in items {
		if i > 0 {strings.write_byte(b, ',')}
		gc_text(b, item)
	}
	strings.write_byte(b, ']')
}

@(private = "file")
gc_state_name :: proc(state: gs.State, inactive: string) -> string {
	switch state {
	case .Active: return "active"
	case .Keep_Forever: return "keepForever"
	case .Not_Configured:
	}
	return inactive
}

@(private = "file")
gc_category :: proc(b: ^strings.Builder, c: gs.Category_Report) {
	strings.write_byte(b, '{')
	gc_key(b, "beforeBytes", true)
	gc_number(b, c.before)
	if c.has_cap {
		gc_key(b, "capAchieved")
		gc_flag(b, c.cap_achieved)
	}
	gc_key(b, "orphanSessionCount")
	gc_number(b, 0)
	gc_key(b, "pendingCleanupCount")
	gc_number(b, 0)
	if c.has_policy {
		gc_key(b, "policy")
		strings.write_byte(b, '{')
		if c.limits.has_age {
			gc_key(b, "maxAgeDays", true)
			gc_number(b, u64(c.limits.age_days))
		}
		if c.limits.has_bytes {
			gc_key(b, "maxTotalBytes", !c.limits.has_age)
			gc_number(b, c.limits.bytes)
		}
		strings.write_byte(b, '}')
	}
	if c.has_source {
		gc_key(b, "policySource")
		gc_text(b, gs.SOURCE_NAMES[c.source])
	}
	gc_key(b, "protected")
	strings.write_byte(b, '{')
	first := true
	for n, reason in c.protected {
		if n == 0 {continue}
		gc_key(b, gs.REASON_CODES[reason], first)
		gc_number(b, n)
		first = false
	}
	strings.write_byte(b, '}')
	gc_key(b, "protectedFamilies")
	strings.write_string(b, "[]")
	gc_key(b, "remainingBytes")
	gc_number(b, c.remaining)
	gc_key(b, "removedBytes")
	gc_number(b, 0)
	gc_key(b, "removedCount")
	gc_number(b, 0)
	gc_key(b, "selectedBytes")
	gc_number(b, 0)
	gc_key(b, "selectedCount")
	gc_number(b, 0)
	gc_key(b, "state")
	gc_text(b, gc_state_name(c.state, "notConfigured"))
	gc_key(b, "workLimitReached")
	gc_flag(b, c.work_limit_reached)
	strings.write_byte(b, '}')
}

@(private = "file")
gc_target :: proc(b: ^strings.Builder, t: gs.Target_Report) {
	strings.write_byte(b, '{')
	gc_key(b, "generated", true)
	strings.write_string(b, `{"removedBytes":0,"removedEntryCount":0}`)
	gc_key(b, "kind")
	gc_text(b, "user" if t.kind == .User else "project")
	gc_key(b, "logs")
	gc_category(b, t.logs)
	gc_key(b, "messages")
	gc_category(b, t.messages)
	if t.has_orphans {
		gc_key(b, "orphanLocks")
		strings.write_string(b, `{"removedCount":0,"selectedCount":0,"skippedBusy":0}`)
	}
	gc_key(b, "reclamation")
	strings.write_byte(b, '[')
	if t.reclaimed_database != "" {
		strings.write_string(b, `{"action":"none","autoVacuum":"unknown","database":`)
		gc_text(b, t.reclaimed_database)
		strings.write_string(b, `,"fileBytesAfter":0,"fileBytesBefore":0,"reclaimedBytes":0,"reusableFreeBytes":0}`)
	}
	strings.write_byte(b, ']')
	gc_key(b, "results")
	gc_category(b, t.results)
	gc_key(b, "root")
	gc_text(b, t.root)
	gc_key(b, "status")
	gc_text(b, "failed" if t.warnings != {} else "completed")
	gc_key(b, "warnings")
	strings.write_byte(b, '[')
	first := true
	for w in gs.Warning {
		if w not_in t.warnings {continue}
		if !first {strings.write_byte(b, ',')}
		gc_text(b, gs.WARNING_CODES[w])
		first = false
	}
	strings.write_string(b, "]}")
}

@(private = "file")
gc_family_summary :: proc(b: ^strings.Builder, s: gs.Summary) {
	strings.write_string(b, `{"beforeBytes":0,"capAchieved":`)
	gc_flag(b, s.cap_achieved)
	strings.write_string(b, `,"deletedFamilies":0,"protectedFamilies":0,"remainingBytes":0,"selectedFamilies":0,"state":`)
	gc_text(b, "followsResults" if s.follows else gc_state_name(s.state, "inactive"))
	strings.write_byte(b, '}')
}

@(private = "file")
gc_json :: proc(b: ^strings.Builder, r: ^gs.Report) {
	dry := r.mode == .Preview
	strings.write_byte(b, '{')
	gc_key(b, "dryRun", true)
	gc_flag(b, dry)
	gc_key(b, "dry_run")
	gc_flag(b, dry)
	gc_key(b, "logs")
	strings.write_string(b, `{"beforeBytes":`)
	gc_number(b, r.log_before)
	gc_key(b, "capAchieved")
	gc_flag(b, r.logs.cap_achieved)
	gc_key(b, "remainingBytes")
	gc_number(b, r.log_remaining)
	strings.write_string(b, `,"removed":0,"selected":0,"state":`)
	gc_text(b, gc_state_name(r.logs.state, "inactive"))
	strings.write_byte(b, '}')
	gc_key(b, "messages")
	gc_family_summary(b, r.messages)
	gc_key(b, "removed")
	strings.write_string(b, "[]")
	gc_key(b, "results")
	gc_family_summary(b, r.results)
	gc_key(b, "skipped")
	gc_strings(b, r.skipped[:])
	gc_key(b, "targets")
	strings.write_byte(b, '[')
	for t, i in r.targets[:r.count] {
		if i > 0 {strings.write_byte(b, ',')}
		gc_target(b, t)
	}
	strings.write_byte(b, ']')
	gc_key(b, "trigger")
	gc_text(b, "manual")
	gc_key(b, "would_delete")
	strings.write_string(b, "[]}\n")
}

@(private = "file")
gc_summary_text :: proc(b: ^strings.Builder, r: ^gs.Report) {
	strings.write_string(b, "gc (dry run)\n" if r.mode == .Preview else "gc complete\n")
	strings.write_string(b, "  removed: 0\n  would delete: 0\n  skipped: ")
	gc_number(b, u64(len(r.skipped)))
	strings.write_byte(b, '\n')
	names := [2]string{"results", "messages"}
	for s, i in ([2]gs.Summary{r.results, r.messages}) {
		strings.write_string(b, "  ")
		strings.write_string(b, names[i])
		strings.write_string(b, ": state=")
		strings.write_string(b, "followsResults" if s.follows else gc_state_name(s.state, "inactive"))
		strings.write_string(b, " selectedFamilies=0 deletedFamilies=0 protectedFamilies=0 beforeBytes=0 remainingBytes=0 capAchieved=")
		gc_flag(b, s.cap_achieved)
		strings.write_byte(b, '\n')
	}
	strings.write_string(b, "  logs: state=")
	strings.write_string(b, gc_state_name(r.logs.state, "inactive"))
	strings.write_string(b, " selected=0 removed=0 beforeBytes=")
	gc_number(b, r.log_before)
	strings.write_string(b, " remainingBytes=")
	gc_number(b, r.log_remaining)
	strings.write_string(b, " capAchieved=")
	gc_flag(b, r.logs.cap_achieved)
	strings.write_byte(b, '\n')
	for t in r.targets[:r.count] {
		strings.write_string(b, "  target: ")
		strings.write_string(b, t.root)
		strings.write_byte(b, '\n')
	}
}

gc_main :: proc(args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	opts, parsed := gc_parse(args)
	if !parsed {return gc_fail(2, "usage: " + GC_USAGE)}
	if opts.help {
		if !write_stdout("Usage: " + GC_USAGE + "\n") {return gc_fail(1, "writing the result failed")}
		return 0
	}
	// Every allocation of one invocation is released together.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return gc_fail(1, "out of memory")}
	defer virtual.arena_destroy(&arena)
	return gc_run(opts, virtual.arena_allocator(&arena))
}

@(private = "file")
gc_run :: proc(opts: Gc_Options, allocator: mem.Allocator) -> int {
	home_text, _ := gc_env("HOME")
	if len(home_text) == 0 || home_text[0] != '/' {return gc_fail(2, "HOME must be an absolute path")}
	xdg, _ := gc_env("XDG_CONFIG_HOME")
	if len(xdg) > 0 && (xdg[0] != '/' || len(xdg) >= gsl.MAX_PATH) {
		return gc_fail(2, "XDG_CONFIG_HOME must be an absolute path")
	}
	if removed, _ := gc_env("NOKO_GC_RETENTION_DAYS"); removed != "" {
		return gc_fail(2, "NOKO_GC_RETENTION_DAYS was removed")
	}

	home, home_ok := gsl.canonical_directory(home_text, allocator)
	cwd, cwd_ok := gsl.canonical_directory(".", allocator)
	if !home_ok || !cwd_ok {return gc_fail(1, "a base directory is unavailable")}
	project := cwd
	if opts.working_dir != "" {
		project_ok: bool
		project, project_ok = gsl.canonical_directory(opts.working_dir, allocator)
		if !project_ok {return gc_fail(1, "the working directory is unavailable")}
		if !gc_within(project, cwd) {return gc_fail(2, "working directory must be within the current project")}
	}

	INVALID :: "invalid retention configuration"
	home_config, home_read := gc_config(home, opts.scope != .Project, allocator)
	// A project equal to HOME is represented by the user target only.
	excluding := gs.Scope.Project if project == home else gs.Scope.User
	project_config, project_read := gc_config(project, opts.scope != excluding, allocator)
	if !home_read || !project_read {return gc_fail(2, INVALID)}
	env_config: gs.Config
	if text, _ := gc_env("NOKO_RETENTION"); text != "" {
		decoded, ok := gs.decode_env(transmute([]u8)text, allocator)
		if !ok {return gc_fail(2, INVALID)}
		env_config = decoded
	}
	if text, _ := gc_env("NOKO_RETENTION_AUTOMATIC"); text != "" {
		switch text {
		case "true", "1": env_config.automatic = true
		case "false", "0": env_config.automatic = false
		case: return gc_fail(2, INVALID)
		}
	}
	user_config := home_config
	gs.merge(&user_config, env_config)
	full_config := home_config
	gs.merge(&full_config, project_config)
	gs.merge(&full_config, env_config)
	full_policy, full_ok := gs.resolve(full_config)
	if !full_ok {return gc_fail(2, INVALID)}

	// The shared session store binding. No configuration byte is read here.
	config_base := xdg
	if config_base == "" {
		config_base = strings.concatenate({home, "/.config"}, allocator)
	}
	bound := gsl.config_entry_absent(config_base)
	database_present := bound && gsl.entry_present(home, DATABASE_PARTS[:])

	Selected :: struct {
		kind:        gs.Kind,
		base, root:  string,
	}
	selected: [gs.MAX_TARGETS]Selected
	count := 0
	if opts.scope != .Project {
		if gsl.entry_present(home, {".noko"}) || gsl.entry_present(home, {".noko", "nokoapp"}) || database_present || !bound {
			root := strings.concatenate({home, "/.noko"}, allocator)
			selected[count] = {.User, home, root}
			count += 1
		}
	}
	if opts.scope != .User && project != home && gsl.entry_present(project, {".noko"}) {
		root := strings.concatenate({project, "/.noko"}, allocator)
		selected[count] = {.Project, project, root}
		count += 1
	}

	inputs: [gs.MAX_TARGETS]gs.Target_Input
	for s, i in selected[:count] {
		policy := full_policy
		if s.kind == .User {
			ok: bool
			policy, ok = gs.resolve(user_config)
			if !ok {return gc_fail(2, INVALID)}
		}
		if !gs.apply_overrides(&policy, opts.overrides, true) {
			return gc_fail(2, "cannot override a category with keepForever enabled")
		}
		inputs[i] = gs.Target_Input{kind = s.kind, root = s.root, policy = policy}
	}
	// The top level fields describe the project policy, else the first target,
	// else the policy of the selected scope.
	summary: gs.Policy
	if count > 0 {
		summary = inputs[count - 1].policy
	} else {
		if opts.scope == .User {
			ok: bool
			summary, ok = gs.resolve(user_config)
			if !ok {return gc_fail(2, INVALID)}
		} else {
			summary = full_policy
		}
		_ = gs.apply_overrides(&summary, opts.overrides, false)
	}

	now := i128(time.to_unix_nanoseconds(time.now()))
	observations: [gs.MAX_TARGETS]gsl.Observation
	for s, i in selected[:count] {
		o := &observations[i]
		gsl.observation_init(o, allocator)
		input := &inputs[i]
		parts := [3]string{".noko", "nokoapp", "logs"}
		depth := 2
		if s.kind == .Project {
			parts = {".noko", "logs", ""}
			depth = 1
		}
		if gsl.directory_state(s.base, parts[:1]) == .Unsafe {
			input.unsafe_root = true
			continue
		}
		if gs.state_of(input.policy.limits[.Logs]) == .Active {
			input.logs = gsl.observe_logs(o, s.base, parts[:depth + 1])
			input.entries = o.entries[:]
		}
		input.generated_failed = !gsl.observe_generated(o, s.base, parts[:depth], now)
		input.aged = o.aged[:]
	}

	store := gs.Store{bound = bound, database = .Present_Or_Unknown if database_present else .Absent}
	if bound {
		relative := strings.join(DATABASE_PARTS[:], "/", allocator)
		store.database_path = strings.concatenate({home, "/", relative}, allocator)
	}
	report, built := gs.build(opts.mode, inputs[:count], store, summary, now, allocator)
	if !built {return gc_fail(1, "the report exceeds its bounds")}

	out := strings.builder_make(allocator)
	if opts.json {gc_json(&out, &report)} else {gc_summary_text(&out, &report)}
	if !write_stdout(strings.to_string(out)) {return gc_fail(1, "writing the result failed")}
	for t in report.targets[:report.count] {
		for w in gs.Warning {
			if w in t.warnings {_ = gc_fail(1, gs.WARNING_CODES[w])}
		}
	}
	return 1 if gs.report_failed(&report) else 0
}
