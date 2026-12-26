#+build darwin
package main

// `noko gc`: argument admission, environment selection and exit mapping.
// odin/gcsweep decides, odin/gcsweep/local reads and odin/gcsweep/remove
// deletes. The report is the default: deletion needs `--yes`, and `--dry-run`
// wins over it. Exit 0 when every target completed, 2 for usage or invalid
// policy and 1 for a failed target, runtime or output.

import ct "../../configtoml"
import flowrun "../../flowrun"
import gs "../../gcsweep"
import gsl "../../gcsweep/local"
import gsr "../../gcsweep/remove"
import tr "../../taskreconcile"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"

GC_USAGE :: "noko gc [--scope user|project|all] [--working-dir PATH] [--yes] [--dry-run] [--output text|json]\n" +
	"       [--results-max-age-days N] [--results-max-total-bytes N]\n" +
	"       [--messages-max-age-days N] [--messages-max-total-bytes N]\n" +
	"       [--logs-max-age-days N] [--logs-max-total-bytes N]"

// Fault control for the gate only: deletion without `--yes`.
GC_DEFAULT_APPLY :: #config(GC_MUTANT_DEFAULT_APPLY, false)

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
	yes, dry := GC_DEFAULT_APPLY, false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--help" || arg == "-h" {
			opts.help = true
			continue
		}
		if arg == "--yes" {
			yes = true
			continue
		}
		if arg == "--dry-run" {
			dry = true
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
	opts.mode = .Apply if yes && !dry else .Preview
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

// False only when the entry is provably missing.
@(private = "file")
gc_exists :: proc(path: string, allocator: mem.Allocator) -> bool {
	name, err := strings.clone_to_cstring(path, allocator)
	if err != nil {return true}
	s: posix.stat_t
	return posix.lstat(name, &s) == .OK || posix.errno() != .ENOENT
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
gc_config :: proc(
	base: string,
	root_selected: bool,
	kept: ^[dynamic]string,
	allocator: mem.Allocator,
) -> (config: gs.Config, ok: bool) {
	data, state := gsl.read_config(base, allocator)
	defer delete(data, allocator)
	switch state {
	case .Absent: return {}, true
	case .Unsafe_Root: return {}, root_selected
	case .Unreadable: return {}, false
	case .Read:
	}
	config = gs.decode_file(data, allocator) or_return
	// Kept workflows of every source protect the shared store.
	if !gs.collect_kept(data, true, kept, allocator) {return {}, false}
	return config, true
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
	kept := make([dynamic]string, allocator)
	home_config, home_read := gc_config(home, opts.scope != .Project, &kept, allocator)
	// A project equal to HOME is represented by the user target only.
	excluding := gs.Scope.Project if project == home else gs.Scope.User
	project_config, project_read := gc_config(project, opts.scope != excluding, &kept, allocator)
	if !home_read || !project_read {return gc_fail(2, INVALID)}
	env_config: gs.Config
	if text, _ := gc_env("NOKO_RETENTION"); text != "" {
		decoded, ok := gs.decode_env(transmute([]u8)text, allocator)
		if !ok {return gc_fail(2, INVALID)}
		if !gs.collect_kept(transmute([]u8)text, false, &kept, allocator) {return gc_fail(2, INVALID)}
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

	// The shared session store binding, resolved once. An invalid runtime
	// configuration deletes nothing anywhere. Its text is never printed.
	bound := false
	mode := opts.mode
	paths: ct.Runtime_Paths
	location, located := ct.resolve_config_path(xdg, home, allocator)
	if located == .None {
		admission := ct.admit_config(location, home, allocator)
		if admission.state != .Invalid {
			bound, paths = true, admission.config.paths
		}
	}
	if !bound {mode = .Preview}
	database_present := bound && gc_exists(paths.database, allocator)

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
	log_parts: [gs.MAX_TARGETS][3]string
	log_depth: [gs.MAX_TARGETS]int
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
		log_parts[i], log_depth[i] = parts, depth + 1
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

	store := gs.Store{bound = bound}
	if bound {store.database_path = paths.database}
	if count > 0 && !inputs[0].unsafe_root && bound && gs.pruning_requested(inputs[:count]) {
		policy := inputs[0].policy
		// Without the defaults the layout is not known to be the default one.
		defaults, known := ct.default_runtime_paths(home, allocator)
		request := gsr.Store_Request {
			database       = paths.database,
			artifact_root  = paths.artifact_root,
			default_layout = known && paths.database == defaults.database && paths.artifact_root == defaults.artifact_root,
			mode           = mode,
			results        = policy.limits[.Results],
			messages       = policy.limits[.Messages],
			independent    = policy.independent,
			kept           = kept[:],
			now            = tr.from_unix_nanos(i64(now)),
		}
		store.run = gsr.run_store(request, allocator)
	}
	if mode == .Apply {
		for s, i in selected[:count] {
			input := &inputs[i]
			if input.logs != .Listed {continue}
			parts := log_parts[i]
			removal, removed := gsr.remove_logs(
				{
					base = s.base,
					parts = parts[:log_depth[i]],
					kind = s.kind,
					entries = input.entries,
					limits = input.policy.limits[.Logs],
					now_ns = now,
					mode = mode,
				},
				allocator,
			)
			input.removal, input.removal_failed = removal, !removed
		}
	}
	report, built := gs.build(mode, inputs[:count], store, summary, now, allocator)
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
