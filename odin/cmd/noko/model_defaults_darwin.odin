package main

// The one place where the private models file meets a command: loading it,
// supplying configured defaults to a provider snapshot and adding them to a
// launch command's argv. Resolution itself is modelconfig.resolve.

import "core:mem"
import "core:mem/virtual"
import modelargs "../../modelargs"
import mc "../../modelconfig"
import mstore "../../modelconfig/store"
import cat "../../modelcatalog"
import pdfcli "../../pdfcli"
import pv "../../providers"

// The stable reason of a config that exists but cannot be used, or "". No file
// and no HOME read as an empty config.
models_status_reason :: proc "contextless" (s: mstore.Status) -> string {
	switch s {
	case .Ready, .Absent, .No_Home: return ""
	case .Unsafe: return "models_config_unsafe"
	case .Busy: return "models_config_busy"
	case .Corrupt: return "models_config_corrupt"
	case .IO: return "models_config_io"
	case .Uncertain: return "models_config_uncertain"
	case .Refused: return "models_config_refused"
	case .Memory: return "out_of_memory"
	}
	return "models_config_io"
}

// A loaded config and the arena its strings live in.
Models_Config :: struct {
	arena:  virtual.Arena,
	config: mc.Config,
	status: mstore.Status,
}

models_config_load :: proc(m: ^Models_Config, home: string) {
	if virtual.arena_init_growing(&m.arena) != nil {
		m.status = .Memory
		return
	}
	m.config, m.status = mstore.load(home, virtual.arena_allocator(&m.arena))
	if models_status_reason(m.status) != "" || m.status != .Ready {
		m.config = {}
	}
}

models_config_destroy :: proc(m: ^Models_Config) {
	virtual.arena_destroy(&m.arena)
}

// Set each driver's configured default. The values are copied into snap.
snapshot_defaults :: proc(snap: ^pv.Snapshot, config: ^mc.Config) {
	for r in mc.Route {
		d, known := pv.driver_parse(mc.route_name(r))
		if !known {continue}
		snap.defaults[d], _ = pv.text_make(mc.resolve(config, r, "").model)
	}
}

// Load and supply in one step. The reason is "" when the config was usable.
// An unusable config leaves the snapshot without defaults.
snapshot_load_defaults :: proc(snap: ^pv.Snapshot, home: string) -> string {
	m: Models_Config
	models_config_load(&m, home)
	defer models_config_destroy(&m)
	snapshot_defaults(snap, &m.config)
	return models_status_reason(m.status)
}

// The fetched lists as catalog rows. They borrow config.
reported_candidates :: proc(config: ^mc.Config, a: mem.Allocator) -> ([]cat.Candidate, bool) {
	total := 0
	for r in mc.Route {
		if _, known := pv.driver_parse(mc.route_name(r)); known {total += len(config.routes[r].models)}
	}
	rows, err := make([]cat.Candidate, total, a)
	if err != nil {return nil, false}
	at := 0
	for r in mc.Route {
		d, known := pv.driver_parse(mc.route_name(r))
		if !known {continue}
		for name in config.routes[r].models {
			rows[at] = {entry = {backend = d, id = name, label = name}, layer = .Reported}
			at += 1
		}
	}
	return rows, true
}

@(private = "file")
needs_model :: proc(route: mc.Route) {
	name := mc.route_name(route)
	_ = pdfcli.write_all(.Err, "noko: error: model: ")
	_ = pdfcli.write_all(.Err, name)
	_ = pdfcli.write_all(.Err, " needs a model: pass one, or run ")
	refreshable := false
	for s in mc.Source {
		if s != .None && s != .Test_Loopback && mc.source_allowed(route, s) {refreshable = true}
	}
	if refreshable {
		_ = pdfcli.write_all(.Err, "noko model refresh --route ")
		_ = pdfcli.write_all(.Err, name)
		_ = pdfcli.write_all(.Err, " or ")
	}
	_ = pdfcli.write_all(.Err, "noko model default set --route ")
	_ = pdfcli.write_all(.Err, name)
	_ = pdfcli.write_all(.Err, " MODEL\n")
}

// The resolved model of a route with no model option, for the claude-code
// commands. Writes the error and returns false when there is none. The result
// is copied to a.
configured_model :: proc(route: mc.Route, a: mem.Allocator) -> (model: string, exit: int) {
	m: Models_Config
	models_config_load(&m, process_home())
	defer models_config_destroy(&m)
	if reason := models_status_reason(m.status); reason != "" {
		_ = pdfcli.write_all(.Err, "noko: error: model: ")
		_ = pdfcli.write_all(.Err, reason)
		_ = pdfcli.write_all(.Err, "\n")
		return "", 1
	}
	resolved := mc.resolve(&m.config, route, "").model
	if resolved == "" {
		needs_model(route)
		return "", 2
	}
	bytes, err := make([]u8, len(resolved), a)
	if err != nil {return "", 1}
	copy(bytes, resolved)
	return string(bytes), 0
}

research_model :: proc() -> (model: string, exit: int) {
	return configured_model(.Claude_Code, context.allocator)
}

// How a command reads the models file. Tests replace it.
Models_Loader :: proc(m: ^Models_Config, home: string)

// Package usage is shown without any settings. The package parser decides what
// is a well formed request for it.
@(private = "file")
package_help_only :: proc(args: []string) -> bool {
	first := 0
	if len(args) > 2 && args[1] == "package" {
		first = 2
	} else if len(args) > 3 && args[1] == "workflow" && args[2] == "package" {
		first = 3
	}
	if first == 0 || (args[first] != "run" && args[first] != "temp-run") {return false}
	command, usage := package_store_parse(args[first:], context.temp_allocator)
	return usage == "" && command.help
}

@(private = "file")
models_failure :: proc(reason: string) {
	_ = pdfcli.write_all(.Err, "noko: error: model: ")
	_ = pdfcli.write_all(.Err, reason)
	_ = pdfcli.write_all(.Err, "\n")
}

// Add configured models to a launch command. exit is zero to continue with out.
// The config is read only when the command leaves a model unnamed. The values
// live as long as the process.
model_args_apply :: proc(args: []string, load: Models_Loader = models_config_load, allocator := context.allocator) -> (out: []string, exit: int) {
	if route, bad := modelargs.refused(args); bad {
		model_refused(route)
		return args, 2
	}
	p := modelargs.plan(args)
	if p.count == 0 || package_help_only(args) {return args, 0}
	// lifetime: out borrows the model names from m, which is never released.
	m, failed := new(Models_Config, allocator)
	if failed != nil {
		models_failure("out_of_memory")
		return args, 1
	}
	load(m, process_home())
	if reason := models_status_reason(m.status); reason != "" {
		models_failure(reason)
		return args, 1
	}
	filled, missing, failure := modelargs.fill(args, &p, &m.config, allocator)
	switch failure {
	case .None:
	case .Missing:
		needs_model(missing)
		return args, 2
	case .Memory:
		models_failure("out_of_memory")
		return args, 1
	}
	for need in p.needs[:p.count] {
		if !need.note {continue}
		r := mc.resolve(&m.config, need.route, "")
		if r.model == "" {continue}
		_ = pdfcli.write_all(.Err, "noko: model: ")
		_ = pdfcli.write_all(.Err, mc.route_name(need.route))
		_ = pdfcli.write_all(.Err, " uses ")
		_ = pdfcli.write_all(.Err, r.model)
		_ = pdfcli.write_all(.Err, " (user default); repeat --model on resume\n" if r.origin == .User else " (fetched default); repeat --model on resume\n")
	}
	return filled, 0
}

// The route and its rule. The refused value is never repeated.
model_refused :: proc(route: mc.Route) {
	for part in ([]string{"noko: error: model: ", mc.route_name(route), ": the model must be ", mc.model_rule_text(route), "\n"}) {
		_ = pdfcli.write_all(.Err, part)
	}
}
