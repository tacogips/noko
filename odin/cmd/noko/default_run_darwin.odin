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
import pkglocal "../../pkgstore/local"
import "core:mem/virtual"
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

// Selection and grant preflight can refuse before a number is taken. Release
// the selection before reservation. Admission can still fail after reservation.
named_run_main :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool = nil) -> int {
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
	access, found := visible_catalog_root(RUN_PREFIX)
	if found == .Refused {
		if !access.fallback {default_say(RUN_PREFIX, "catalog unavailable")}
		return 1
	}
	root_open := found == .Ready
	defer if root_open {catalog_close_root(access.root)}
	owner: catalog.Owner
	owner_open := false
	if root_open {
		err: catalog.Error
		owner, err = visible_catalog_open(access, RUN_PREFIX)
		if err != .None && !(access.fallback && err == .Missing) {
			return 1 if access.fallback && err == .Busy else catalog_exit(err)
		}
		owner_open = err == .None
	}
	catalog_present := owner_open
	defer if owner_open {_ = catalog.close(&owner)}
	caller := catalog.Caller{principal = "local", read = true}
	detail: catalog.Registry_Detail
	defer catalog.release_registry_detail(&detail, context.allocator)
	user_present := false
	if owner_open {
		derr: catalog.Error
		detail, derr = catalog.registry_detail(&owner, caller, name, false, context.allocator)
		if derr != .None && derr != .Missing {return catalog_exit(derr)}
		user_present = derr == .None
	}

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return direct_memory_failure()}
	defer virtual.arena_destroy(&arena)
	visible: Visible_Workflow_Host
	{
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		if !visible_workflow_init(&visible, caller, .Auto) {
			default_say(RUN_PREFIX, VISIBLE_UNAVAILABLE)
			return 1
		}
	}
	observed: pkglocal.Visible_Read
	defer pkglocal.visible_read_destroy(&observed)
	selected, problem := visible_package_lookup(&visible, &observed, .Auto, name, user_present)
	if problem != "" {
		default_say(RUN_PREFIX, problem)
		return 1
	}
	token_buf: [256]u8
	token: string
	sequence: i64
	agents: u32
	instance: [32]u8
	reply_ok := true
	if selected != nil {
		if !selected.active {
			default_say(RUN_PREFIX, "workflow \"", name, "\" is deactivated")
			return 1
		}
		sequence = selected.generation
		spelled: bool
		token, spelled = snapshot_token(token_buf[:], {authority = selected.authority, id = selected.id, sequence = sequence})
		if !spelled {return named_failure(1, "invalid package workflow coordinate")}
		req, parsed := named_request(home, "1", token, tail)
		if !parsed {return named_failure(2, "invalid arguments")}
		if !runhost.catalog_grant_preflight(req) {return named_failure(1, "denied")}
		plan, diag := ph.open_inputs(selected.source, ph.input_view(&inputs), ph.local_caps(req.has_grant || req.profile_mode), context.allocator)
		if diag.code != .None {
			if diag.code == .Denied {return named_failure(1, "denied")}
			if ph.caller_diagnostic(diag) {return named_failure(2, "invalid input")}
			return named_failure(1, "invalid package workflow plan")
		}
		defer fp.release(&plan)
		summary, summarized := fp.summary(&plan)
		if !summarized || summary.id != name || summary.revision != selected.revision {
			return named_failure(1, "package workflow changed")
		}
		agents, instance = summary.agents, summary.instance
		if o.reply == .Named_JSON {reply_ok = named_reply_preflight(&plan, context.allocator)}
	} else {
		if !user_present {
			if owner_open {return named_unknown(&owner, caller, name)}
			default_say(RUN_PREFIX, NO_WORKFLOW_TEXT)
			return 1
		}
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
		// The selection owns the plan. Report the verdict after checked cleanup and grant preflight.
		if summarized && spelled && o.reply == .Named_JSON {
			reply_ok = named_reply_preflight(&selection.plan, context.allocator)
		}
		finished := catalog.finish(&selection) == .None
		if !summarized || !spelled || !finished {
			default_say(RUN_PREFIX, "the workflow catalog could not be read")
			return 1
		}
	}
	if owner_open {
		close_state, close_error := catalog.close_checked(&owner)
		owner_open = close_state == .Retained
		if close_error != .None {
			default_say(RUN_PREFIX, "the workflow catalog could not be read")
			return 1
		}
	}
	if agents > 0 && .Authorize_Launch not_in o.present {
		default_say(RUN_PREFIX, "workflow \"", name,
		            "\" starts agents; allow it with: --authorize-launch --claude PATH --workdir DIR --home DIR")
		return 1
	}
	if selected == nil {
		preview, parsed := named_request(home, "1", token, tail)
		if !parsed {return named_failure(2, "invalid arguments")}
		if !runhost.catalog_grant_preflight(preview) {return named_failure(1, "denied")}
	}
	if !reply_ok {return named_failure(1, "result unavailable")}

	catalog_run_pause(CATALOG_RUN_NAMED_PREFLIGHT)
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
	req, parsed := named_request(path, number, token, tail)
	if !parsed {
		default_say(RUN_PREFIX, "invalid arguments")
		return 2
	}
	if code := direct_add_inputs(o, variables, &req.inputs); code != 0 {return code}
	// lifetime: visible and the preflight observation live through release.
	state := Named_Run_State{
		access = access, root_open = root_open, catalog_present = catalog_present,
		visible = &visible, preflight = selected, instance = instance,
	}
	code := named_combined_start(&state, &req, completed, o.reply)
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

@(private = "file")
named_request :: proc(path, number, token: string, tail: []string) -> (runhost.Request, bool) {
	request: [directrun.MAX_DELEGATED + 6]string
	count := copy(request[:], []string{"--store", path, "--run-id", number, "--catalog-snapshot", token})
	count += copy(request[count:], tail)
	req, kind := runhost.parse_request("run", request[:count])
	return req, kind == .Ok && req.has_snapshot
}

named_failure :: proc(code: int, message: string) -> int {
	default_say(RUN_PREFIX, message)
	return code
}
