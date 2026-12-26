#+build darwin
package main

// `noko run <workflow-id>`: the registered head of the default catalog, run in
// the next free folder of the default run store
// (docs/migration/noko-run-defaults.md, section 6.1). Composition only.

import approot "../../approot"
import catalog "../../catalog"
import directrun "../../directrun"
import fp "../../flowplan"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import runhost "../../runhost"
import runhome "../../runhome"
import "core:fmt"
import "core:strings"
import "core:time"

@(private = "file")
RUN_PREFIX :: "noko: run: "
@(private = "file")
MAX_NAMED_WORKFLOWS :: 20

// The line about a run folder that is not private.
default_unsafe_run_say :: proc(prefix: string, n: u64, facts: ^runhome.Facts) {
	digits: [runhome.MAX_NAME]u8
	name := runhome.number_text(n, &digits)
	if facts.inside {
		default_say(prefix, "~/.noko/nokoapp/runs/", name,
		            " contains an entry that is a link, has the wrong type or owner, or is not private")
		return
	}
	default_say(prefix, "~/.noko/nokoapp/runs/", name, " ", approot.cause_text(facts.cause))
}

// The exit status of a refusal to reserve or list run folders.
default_runs_failure :: proc(prefix: string, failure: runhome.Failure) -> int {
	switch failure.reason {
	case .None: return 0
	case .No_Home:
		default_no_home_say(prefix)
		return 2
	case .Unsafe, .IO:
		if failure.why.cause == .None {
			default_say(prefix, "~/.noko/nokoapp/runs cannot be used")
		} else {
			default_refusal_say(prefix, .Runs, failure.why)
		}
	case .Full, .Contended: default_say(prefix, "no run number is available")
	case .Too_Many: default_say(prefix, "there are too many runs in ", "~/.noko/nokoapp/runs")
	}
	return 1
}

@(private = "file")
named_unknown :: proc(owner: ^catalog.Owner, caller: catalog.Caller, name: string) -> int {
	heads, err := catalog.registry_heads(owner, caller, context.allocator)
	if err != .None {return catalog_exit(err)}
	defer catalog.release_registry_heads(heads, context.allocator)
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "there is no workflow \"")
	strings.write_string(&b, name)
	strings.write_string(&b, "\"")
	if len(heads) == 0 {
		strings.write_string(&b, "; ")
		strings.write_string(&b, NO_WORKFLOW_TEXT)
	} else {
		strings.write_string(&b, "; registered: ")
		for head, i in heads[:min(len(heads), MAX_NAMED_WORKFLOWS)] {
			if i > 0 {strings.write_string(&b, ", ")}
			strings.write_string(&b, head.id)
		}
		if len(heads) > MAX_NAMED_WORKFLOWS {
			buf: [48]u8
			strings.write_string(&b, fmt.bprintf(buf[:], " and %d more", len(heads) - MAX_NAMED_WORKFLOWS))
		}
	}
	default_say(RUN_PREFIX, strings.to_string(b))
	return 1
}

// catalog_run_begin, waiting while another command holds the default catalog.
@(private = "file")
named_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
	start := time.tick_now()
	delay := 20 * time.Millisecond
	for {
		status := catalog_run_begin(ctx, out)
		if status != .Busy {return status}
		if !default_catalog_wait(start, &delay) {
			default_say(RUN_PREFIX, CATALOG_BUSY_TEXT)
			return status
		}
	}
}

// Everything that can refuse happens before a number is taken. The selection
// is released before the number is reserved, so no catalog lock is held.
named_run_main :: proc(o: ^directrun.Run_Options, tail: []string) -> int {
	name := o.positional[0]
	variables, variables_err := new(Direct_Variables)
	if variables_err != nil {return direct_memory_failure()}
	defer free(variables)
	defer direct_release_variables(variables)
	if code := direct_load_variables(o, variables); code != 0 {return code}
	inputs: ph.Input_Set
	if code := direct_add_inputs(o, variables, &inputs); code != 0 {return code}

	home := process_home()
	if home == "" {
		default_no_home_say(RUN_PREFIX)
		return 2
	}
	access, found := catalog_cli_root(.Read, RUN_PREFIX)
	switch found {
	case .Ready:
	case .Absent:
		default_say(RUN_PREFIX, NO_WORKFLOW_TEXT)
		return 1
	case .Refused:
		if !access.fallback {default_say(RUN_PREFIX, "catalog unavailable")}
		return 1
	}
	defer catalog_close_root(access.root)

	token_buf: [256]u8
	token: string
	sequence: i64
	agents: u32
	{
		owner, err := catalog_cli_open(access, .Read, RUN_PREFIX)
		if err != .None {
			if access.fallback && err == .Missing {
				default_say(RUN_PREFIX, NO_WORKFLOW_TEXT)
				return 1
			}
			return 1 if access.fallback && err == .Busy else catalog_exit(err)
		}
		open := true
		defer if open {_ = catalog.close(&owner)}
		caller := catalog.Caller{principal = "local", read = true}
		detail, derr := catalog.registry_detail(&owner, caller, name, false, context.allocator)
		if derr == .Missing {return named_unknown(&owner, caller, name)}
		if derr != .None {return catalog_exit(derr)}
		delete(detail.head.id, context.allocator)
		if !detail.head.active {
			default_say(RUN_PREFIX, "workflow \"", name, "\" is deactivated; turn it on with: noko workflow activate ", name)
			return 1
		}
		sequence = detail.head.sequence
		head := catalog.Snapshot{authority = owner.root.authority, id = name, sequence = sequence}
		selection, se := catalog.select_head_plan_inputs(&owner, caller, head, ph.input_view(&inputs), context.allocator)
		#partial switch se {
		case .None:
		case .Invalid_Input:
			default_say(RUN_PREFIX, "the variables do not match what workflow \"", name, "\" declares")
			return 2
		case .Conflict:
			buf: [32]u8
			default_say(RUN_PREFIX, "a variable differs from the value stored with version ", fmt.bprintf(buf[:], "%d", sequence),
			            " of \"", name, "\"")
			return 1
		case:
			return catalog_exit(se)
		}
		summary, summarized := fp.summary(&selection.plan)
		agents = summary.agents
		spelled: bool
		token, spelled = snapshot_token(token_buf[:], selection.key)
		finished := catalog.finish(&selection) == .None
		open = false
		closed := catalog.close(&owner) == .None
		if !summarized || !spelled || !finished || !closed {
			default_say(RUN_PREFIX, "the workflow catalog could not be read")
			return 1
		}
	}
	if agents > 0 && .Authorize_Launch not_in o.present {
		default_say(RUN_PREFIX, "workflow \"", name,
		            "\" starts agents; allow it with: --authorize-launch --claude PATH --workdir DIR --home DIR")
		return 1
	}

	n, failure := runhome.reserve(home)
	if failure.reason != .None {return default_runs_failure(RUN_PREFIX, failure)}
	digits: [runhome.MAX_NAME]u8
	number := runhome.number_text(n, &digits)
	line: [512]u8
	// A write failure does not stop the run; the run is what matters.
	_ = pdfcli.write_all(.Err, fmt.bprintf(line[:], "noko: run %s: starting %s version %d\n", number, name, sequence))
	_ = pdfcli.write_all(.Err, fmt.bprintf(line[:], "noko: see it again with: noko session show %s\n", number))
	if .Model in o.present {
		_ = pdfcli.write_all(.Err, fmt.bprintf(line[:], "noko: run %s uses model %s; resume it with the same grant and --model\n", number, o.values[.Model]))
	}

	path_buf: [approot.MAX_PATH]u8
	path, rooted := runhome.root(home, n, path_buf[:])
	if !rooted {
		default_say(RUN_PREFIX, "the run folder path is too long")
		return 1
	}
	request: [directrun.MAX_DELEGATED + 6]string
	count := copy(request[:], []string{"--store", path, "--run-id", number, "--catalog-snapshot", token})
	count += copy(request[count:], tail)
	req, kind := runhost.parse_request("run", request[:count])
	if kind != .Ok || !req.has_snapshot {
		default_say(RUN_PREFIX, "invalid arguments")
		return 2
	}
	if code := direct_add_inputs(o, variables, &req.inputs); code != 0 {return code}
	begin := named_begin if access.fallback else catalog_run_begin
	code := direct_catalog_start(access.root, &req, begin)
	if code != 0 {
		facts, inspected := runhome.inspect(home, n)
		switch {
		case inspected.reason != .None:
		case facts.present && !facts.private:
			default_unsafe_run_say(RUN_PREFIX, n, &facts)
		case facts.present && !facts.journal:
			default_say("noko: ", "run ", number, " was not recorded; no step was started")
		}
	}
	return code
}
