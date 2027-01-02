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

@(private = "file")
Named_Check :: enum u8 {Invalid, Missing_Grant, Bad_Request, Denied, Check_Grant, Bad_Reply, Pin}

@(private = "file")
Named_Inspection :: struct {
	home, token: string,
	tail: []string,
	authorized, explicit, reply_ok: bool,
	needs_agent: bool,
	decision: Named_Check,
}

@(private = "file")
named_check :: proc(ctx: rawptr, plan: ^fp.Plan) -> bool {
	check := (^Named_Inspection)(ctx)
	summary, summarized := fp.summary(plan)
	if !summarized || check.token == "" {return false}
	check.needs_agent = summary.agents > 0
	check.reply_ok = !check.explicit || named_reply_preflight(plan, context.allocator)
	if check.needs_agent && !check.authorized {
		check.decision = .Missing_Grant
		return false
	}
	preview, parsed := named_request(check.home, "1", check.token, check.tail)
	if !parsed {
		check.decision = .Bad_Request
		return false
	}
	// The supplied-grant predicate probes caller paths. Run it after closing the writer.
	if preview.has_grant {
		check.decision = .Check_Grant
		return false
	}
	if !runhost.catalog_grant_preflight(preview) {
		check.decision = .Denied
		return false
	}
	if !check.reply_ok {
		check.decision = .Bad_Reply
		return false
	}
	check.decision = .Pin
	return true
}

@(private = "file")
Named_Preflight_Catalog :: struct {
	access: Catalog_Access,
	root_open, owner_open: bool,
	owner: catalog.Owner,
}

@(private = "file")
named_close_owner :: proc(state: ^Named_Preflight_Catalog) -> bool {
	if !state.owner_open {return true}
	closed, err := catalog.close_checked(&state.owner)
	state.owner_open = closed == .Retained
	return closed == .Closed && err == .None
}

@(private = "file")
named_catalog_read_failure :: proc() -> int {
	return named_failure(1, "the workflow catalog could not be read")
}

@(private = "file")
named_missing_grant :: proc(name: string) -> int {
	default_say(RUN_PREFIX, "workflow \"", name,
	            "\" starts agents; allow it with: --authorize-launch --claude PATH --workdir DIR --home DIR")
	return 1
}

@(private = "file")
named_selection_error :: proc(err: catalog.Error, head: catalog.Snapshot, compare: bool) -> int {
	#partial switch err {
	case .Invalid_Input:
		default_say(RUN_PREFIX, "the variables do not match what workflow \"", head.id, "\" declares")
		return 2
	case .Conflict:
		if !compare {
			buf: [32]u8
			default_say(RUN_PREFIX, "a variable differs from the value stored with version ", fmt.bprintf(buf[:], "%d", head.sequence),
			            " of \"", head.id, "\"")
			return 1
		}
	}
	return catalog_exit(err)
}

@(private = "file")
named_default_root_current :: proc(access: Catalog_Access) -> (same, closed: bool) {
	if !access.fallback {return true, true}
	current, found := visible_catalog_root("")
	if found != .Ready {return false, true}
	same = current.fallback && current.root.device == access.root.device && current.root.inode == access.root.inode &&
	       current.root.config_device == access.root.config_device && current.root.config_inode == access.root.config_inode
	return same, catalog_close_root_checked(current.root)
}

@(private = "file")
named_user_preflight :: proc(state: ^Named_Preflight_Catalog, caller: catalog.Caller, head: catalog.Snapshot,
                             inputs: ph.Inputs, inspection: Named_Inspection) -> int {
	check := inspection
	database, reservation := state.owner.identity, state.owner.reservation
	// lifetime: check and its caller-owned strings are borrowed synchronously;
	// named_check keeps only its verdict and never retains the borrowed plan.
	result, pair, err := catalog.check_head_inputs(&state.owner, caller, head, inputs, context.allocator, named_check, &check)
	closed := named_close_owner(state)
	if result == .Finish_Failed {return named_catalog_read_failure()}
	if err != .None {return named_selection_error(err, head, false)}
	if !closed {return named_catalog_read_failure()}
	if result == .Finished && check.decision == .Pin {return 0}
	if result != .Inspected {return named_catalog_read_failure()}
	switch check.decision {
	case .Invalid, .Pin: return named_catalog_read_failure()
	case .Missing_Grant: return named_missing_grant(head.id)
	case .Bad_Request: return named_failure(2, "invalid arguments")
	case .Denied: return named_failure(1, "denied")
	case .Bad_Reply: return named_failure(1, "result unavailable")
	case .Check_Grant:
	}
	preview, parsed := named_request(check.home, "1", check.token, check.tail)
	if !parsed || !preview.has_grant {return named_failure(2, "invalid arguments")}
	if !runhost.catalog_grant_preflight(preview) {return named_failure(1, "denied")}
	if !check.needs_agent {return named_failure(1, "denied")}
	if !check.reply_ok {return named_failure(1, "result unavailable")}

	catalog_run_pause(CATALOG_RUN_NAMED_GRANT_REOPEN)
	state.owner, err = visible_catalog_open(state.access, RUN_PREFIX)
	if err != .None {return 1 if state.access.fallback && err == .Busy else catalog_exit(err)}
	state.owner_open = true
	if state.owner.root.authority != head.authority || state.owner.identity != database || state.owner.reservation != reservation {
		return catalog_exit(.Conflict)
	}
	same_root, probe_closed := named_default_root_current(state.access)
	if !probe_closed {return named_catalog_read_failure()}
	if !same_root {return catalog_exit(.Conflict)}
	selection, selected := catalog.select_plan_inputs(&state.owner, caller, head, pair.revision, pair.instance, inputs, context.allocator)
	if selected != .None {return named_selection_error(selected, head, true)}
	finished := catalog.finish(&selection) == .None
	closed = named_close_owner(state)
	if !finished || !closed {return named_catalog_read_failure()}
	return 0
}

// Selection and grant preflight can refuse before a number is taken. Release
// the selection before reservation. Admission can still fail after reservation.
named_run_main :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool = nil) -> int {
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
	state := Named_Preflight_Catalog{access = access, root_open = found == .Ready}
	code := named_run_at_root(o, tail, completed, home, variables, &inputs, &state)
	// Preserve any earlier diagnostic. Only a retained owner may be retried,
	// and its root descriptors must stay live until it is consumed.
	owner_closed := named_close_owner(&state)
	if state.owner_open {_ = named_close_owner(&state)}
	root_closed := true
	if state.root_open && !state.owner_open {root_closed = catalog_close_root_checked(state.access.root)}
	if code == 0 && (!owner_closed || !root_closed) {return named_catalog_read_failure()}
	return code
}

@(private = "file")
named_run_at_root :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool, home: string,
                          variables: ^Direct_Variables, inputs: ^ph.Input_Set, state: ^Named_Preflight_Catalog) -> int {
	name := o.positional[0]
	access := state.access
	if state.root_open {
		err: catalog.Error
		state.owner, err = visible_catalog_open(access, RUN_PREFIX)
		if err != .None && !(access.fallback && err == .Missing) {
			return 1 if access.fallback && err == .Busy else catalog_exit(err)
		}
		state.owner_open = err == .None
	}
	catalog_present := state.owner_open
	caller := catalog.Caller{principal = "local", read = true}
	detail: catalog.Registry_Detail
	defer catalog.release_registry_detail(&detail, context.allocator)
	user_present := false
	if catalog_present {
		derr: catalog.Error
		detail, derr = catalog.registry_detail(&state.owner, caller, name, false, context.allocator)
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
	instance: [32]u8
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
		if req.has_grant && !named_close_owner(state) {return named_catalog_read_failure()}
		if !runhost.catalog_grant_preflight(req) {return named_failure(1, "denied")}
		plan, diag := ph.open_inputs(selected.source, ph.input_view(inputs), ph.local_caps(req.has_grant || req.profile_mode), context.allocator)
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
		instance = summary.instance
		reply_ok := o.reply != .Named_JSON || named_reply_preflight(&plan, context.allocator)
		if !named_close_owner(state) {return named_catalog_read_failure()}
		if summary.agents > 0 && .Authorize_Launch not_in o.present {return named_missing_grant(name)}
		if req.has_grant && summary.agents == 0 {return named_failure(1, "denied")}
		if !reply_ok {return named_failure(1, "result unavailable")}
	} else {
		if !user_present {
			if catalog_present {return named_unknown(&state.owner, caller, name)}
			default_say(RUN_PREFIX, NO_WORKFLOW_TEXT)
			return 1
		}
		if !detail.head.active {
			default_say(RUN_PREFIX, "workflow \"", name, "\" is deactivated; turn it on with: noko workflow activate ", name)
			return 1
		}
		sequence = detail.head.sequence
		head := catalog.Snapshot{authority = state.owner.root.authority, id = name, sequence = sequence}
		token, _ = snapshot_token(token_buf[:], head)
		if code := named_user_preflight(state, caller, head, ph.input_view(inputs), Named_Inspection{
			home = home, token = token, tail = tail,
			authorized = .Authorize_Launch in o.present, explicit = o.reply == .Named_JSON,
		}); code != 0 {return code}
	}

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
	run_state := Named_Run_State{
		access = access, root_open = state.root_open, catalog_present = catalog_present,
		visible = &visible, preflight = selected, instance = instance,
	}
	code := named_combined_start(&run_state, &req, completed, o.reply)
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
