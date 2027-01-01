#+build darwin
package main

// `noko run` and `noko workflow-call` (docs/migration/noko-legacy-direct-run.md).
// Composition only. directrun parses and decides, the catalog selects and
// admits, the existing runners execute and callstep keeps the receipt.
// Diagnostics are fixed text and never carry supplied payloads or paths.

import catalog "../../catalog"
import callstep "../../callstep"
import decide "../../callstep/decide"
import directrun "../../directrun"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import phcli "../../planhost/cli"
import runhost "../../runhost"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:time"

@(private)
RUN_COMMAND :: "run"
@(private = "file")
CALL_COMMAND :: "workflow-call"
// Inline and file variables plus one source for each --var.
@(private = "file")
MAX_DIRECT_SOURCES :: directrun.MAX_BINDINGS + 2
@(private = "file")
CALL_TICKET :: 1

@(private)
fail_direct :: proc(exit: int, command, category: string, detail: string = "") -> int {
	buf: [200]u8
	line := fmt.bprintf(buf[:], "noko: %s %s%s%s\n", command, category, ": " if detail != "" else "", detail)
	_ = pdfcli.write_all(.Err, line)
	return exit
}

// Inline text is borrowed from argv. File text is owned and wiped.
@(private)
Direct_Source :: struct {
	bytes: []u8,
	owned: bool,
}

@(private)
direct_release_source :: proc(s: ^Direct_Source) {
	if s.owned && s.bytes != nil {
		mem.zero_explicit(raw_data(s.bytes), len(s.bytes))
		delete(s.bytes, context.allocator)
	}
	s^ = {}
}

// A file source, or inline text where `@FILE` names a project file.
@(private)
direct_load_source :: proc(command, value: string, file: bool, deadline: time.Tick = {}, stop: proc() -> bool = nil) -> (Direct_Source, int) {
	path := value
	if !file {
		if len(value) == 0 || value[0] != '@' {return {bytes = transmute([]u8)value}, 0}
		path = value[1:]
	}
	project := catalog_input_directory() if command == RUN_COMMAND else catalog_project_directory()
	if project < 0 {return {}, fail_direct(1, command, "project root unavailable")}
	bytes, err := catalog.read_input_file(project, path, nil, context.allocator, deadline, stop)
	closed := posix.close(posix.FD(project)) == .OK
	if !closed {
		source := Direct_Source{bytes = bytes, owned = true}
		direct_release_source(&source)
		return {}, fail_direct(1, command, "cannot close project root")
	}
	if (stop != nil && stop()) || (deadline != {} && time.tick_diff(time.tick_now(), deadline) <= 0) {
		source := Direct_Source{bytes = bytes, owned = true}
		direct_release_source(&source)
		return {}, 1
	}
	if err == .Out_Of_Memory {return {}, fail_direct(1, command, "out of memory")}
	if err != .None {return {}, fail_direct(2, command, "invalid input", "unreadable or unsafe file")}
	return {bytes = bytes, owned = true}, 0
}

// Merged `noko run` variables. Every name and value borrows argv or one of the
// decoded sources, which stay alive until the run returns.
Direct_Variables :: struct {
	merged:  directrun.Variables,
	decoded: [MAX_DIRECT_SOURCES]^callstep.Inputs,
	n:       int,
}

direct_release_variables :: proc(v: ^Direct_Variables) {
	for inputs in v.decoded[:v.n] {callstep.release_inputs(inputs)}
	v^ = {}
}

// The refusal of an allocation before anything was reserved or launched.
direct_memory_failure :: proc() -> int {
	return fail_direct(1, RUN_COMMAND, "out of memory")
}

@(private = "file")
direct_invalid :: proc(err: callstep.Input_Error) -> int {
	if err == .Out_Of_Memory {return fail_direct(1, RUN_COMMAND, "out of memory")}
	buf: [48]u8
	return fail_direct(2, RUN_COMMAND, "invalid input", fmt.bprintf(buf[:], "%v", err))
}

// One JSON object source. Later names replace earlier ones.
@(private = "file")
direct_merge_object :: proc(v: ^Direct_Variables, bytes: []u8) -> int {
	inputs, err := callstep.prepare_inputs(bytes, true, nil, false, context.allocator)
	if err != .None {return direct_invalid(err)}
	v.decoded[v.n] = inputs
	v.n += 1
	for pair in inputs.pairs[:inputs.n_pairs] {
		if !directrun.merge_binding(&v.merged, pair.name, pair.value) {return direct_invalid(.Binding_Count)}
	}
	if inputs.message_kind != .Absent {
		if inputs.message_kind != .String {return direct_invalid(.Non_Text_Binding)}
		if !directrun.merge_binding(&v.merged, "message", callstep.incoming(inputs)) {return direct_invalid(.Binding_Count)}
	}
	return 0
}

// A `--var` value is raw text unless it is a JSON document. A JSON string is
// decoded. Any other JSON kind is not a text binding.
@(private = "file")
direct_merge_var :: proc(v: ^Direct_Variables, pair: string) -> int {
	name, value, ok := directrun.split_var(pair)
	if !ok {return fail_direct(2, RUN_COMMAND, "invalid input", "--var needs KEY=VALUE")}
	inputs, err := callstep.prepare_inputs(nil, false, transmute([]u8)value, true, context.allocator)
	#partial switch err {
	case .Invalid_Json:
	case .None:
		v.decoded[v.n] = inputs
		v.n += 1
		if inputs.message_kind != .String {return direct_invalid(.Non_Text_Binding)}
		value = callstep.incoming(inputs)
	case:
		return direct_invalid(err)
	}
	if !directrun.merge_binding(&v.merged, name, value) {return direct_invalid(.Binding_Count)}
	return 0
}

// `--variables`, then `--variables-file`, then every `--var`. The result is zero
// or the exit status of the refusal.
direct_load_variables :: proc(o: ^directrun.Run_Options, v: ^Direct_Variables) -> int {
	total := 0
	for option in ([?]directrun.Option{.Variables, .Variables_File}) {
		if option not_in o.present {continue}
		source, code := direct_load_source(RUN_COMMAND, o.values[option], option == .Variables_File)
		if code != 0 {return code}
		defer direct_release_source(&source)
		fits: bool
		total, fits = directrun.add_raw(total, len(source.bytes))
		if !fits {return direct_invalid(.Too_Large)}
		if code = direct_merge_object(v, source.bytes); code != 0 {return code}
	}
	for pair in o.vars[:o.n_vars] {
		fits: bool
		total, fits = directrun.add_raw(total, len(pair))
		if !fits {return direct_invalid(.Too_Large)}
		if code := direct_merge_var(v, pair); code != 0 {return code}
	}
	return 0
}

// Variables and dependency permissions of one durable request. The request
// borrows them, so they live until it ran.
direct_add_inputs :: proc(o: ^directrun.Run_Options, variables: ^Direct_Variables, inputs: ^ph.Input_Set) -> int {
	for pair in variables.merged.pairs[:variables.merged.n] {
		if ph.input_add_binding(inputs, pair.name, pair.value) != .None {return direct_invalid(.Binding_Count)}
	}
	for id in o.dependencies[:o.n_dependencies] {
		if ph.input_add_dependency(inputs, id) != .None {return fail_direct(2, RUN_COMMAND, "invalid input", "dependency limit")}
	}
	return 0
}

// Starts one parsed catalog request over an open root. begin takes the catalog
// writer and is catalog_run_begin or a wrapper that waits for it.
direct_catalog_start :: proc(root: catalog.Verified_Root, req: ^runhost.Request, begin: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status, completed: ^bool = nil) -> int {
	if !catalog_run_roots_apart(root, req.root) {return fail_direct(1, RUN_COMMAND, "store root refused")}
	state := Catalog_Run_State{
		root     = root,
		expected = catalog.Snapshot{authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
		inputs   = ph.input_view(&req.inputs),
	}
	host := runhost.Catalog_Host{ctx = &state, begin = begin, revalidate = catalog_run_revalidate, release = catalog_run_release}
	code := runhost.catalog_main(req^, &host, completed = completed)
	// The host releases after publication. An early return leaves the abort here.
	if state.opened && !catalog_run_release(&state) && code == 0 {code = 1}
	return code
}

// The durable catalog route. The grant and keys are judged by the runner's own
// parser before any variable file, catalog or store is opened.
@(private = "file")
direct_catalog_run :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool = nil) -> int {
	req, kind := runhost.parse_request("run", tail)
	if kind != .Ok || !req.has_snapshot {return fail_direct(2, RUN_COMMAND, "invalid arguments")}

	variables, variables_err := new(Direct_Variables)
	if variables_err != nil {return direct_memory_failure()}
	defer free(variables)
	defer direct_release_variables(variables)
	if code := direct_load_variables(o, variables); code != 0 {return code}
	if code := direct_add_inputs(o, variables, &req.inputs); code != 0 {return code}

	access, found := catalog_cli_root(.Read, "noko: run: ")
	if found == .Absent {return fail_direct(1, RUN_COMMAND, "catalog unavailable", NO_WORKFLOW_TEXT)}
	if found != .Ready {return 1 if access.fallback else fail_direct(1, RUN_COMMAND, "catalog unavailable")}
	defer catalog_close_root(access.root)
	return direct_catalog_start(access.root, &req, catalog_run_begin, completed)
}

@(private = "file")
NAMED_JSON_HELP :: "Local named JSON: noko run <workflow-id> --output json\n" +
	"                  noko workflow run <workflow-id> --output json\n" +
	"An authored final literal returns a string. A two-step authored literal-to-pass workflow returns a JSON object. A confirmed failure, cancellation, or timeout returns null.\n"

@(private = "file")
direct_named_run :: proc(options: ^directrun.Run_Options, completed: ^bool) -> int {
	buf: [directrun.MAX_DELEGATED]string
	tail := directrun.delegated_tail(options, &buf)
	return named_run_main(options, tail, completed)
}

// The workflow spelling claims only explicit output at an option boundary.
direct_named_alias_main :: proc(args: []string, completed: ^bool) -> (int, bool) {
	options, refusal, claimed := directrun.parse_named_alias(args)
	if !claimed {return 0, false}
	if refusal.code != .None {return fail_direct(2, RUN_COMMAND, directrun.refusal_text(refusal.code), refusal.name), true}
	if options.route != .Named || options.reply != .Named_JSON {
		return fail_direct(2, RUN_COMMAND, directrun.refusal_text(.Unsupported), "--output"), true
	}
	return direct_named_run(&options, completed), true
}

direct_run_main :: proc(args: []string, completed: ^bool = nil) -> int {
	options, refusal := directrun.parse_run(args)
	// The legacy parser selects submit before named admission. Consult the
	// explicit parser only for an output option on a selected named route.
	if options.route == .Named && .Output in options.present {
		code, claimed := direct_named_alias_main(args, completed)
		if claimed {return code}
		return fail_direct(2, RUN_COMMAND, directrun.refusal_text(.Unsupported), "--output")
	}
	if refusal.code != .None {return fail_direct(2, RUN_COMMAND, directrun.refusal_text(refusal.code), refusal.name)}
	if options.help {
		fr.native_ignore_sigpipe()
		return 0 if pdfcli.write_all(.Out, directrun.RUN_HELP_TEXT + NAMED_JSON_HELP) else 1
	}
	if options.route == .Submit {return submit_run(&options)}
	if options.route == .Named {return direct_named_run(&options, completed)}
	buf: [directrun.MAX_DELEGATED]string
	tail := directrun.delegated_tail(&options, &buf)
	switch options.route {
	case .Standalone: return phcli.run_main(tail, completed)
	case .Durable:
		if options.present & directrun.EFFECTIVE_OPTIONS != {} {return direct_effective_run(&options, tail, completed)}
		return runhost.process_main(RUN_COMMAND, tail, completed = completed)
	case .Catalog: return direct_catalog_run(&options, tail, completed)
	case .Named, .Submit: return 2
	}
	return 2
}

// The worker bridge of a whole admitted target plan. Two stable records, one
// for each concurrent slot, as in planhost/cli.
@(private = "file")
Direct_Worker :: struct {
	agent: fr.Agent_Rec,
	slot:  ^local.Slot,
}

@(private = "file")
Direct_Bridge :: struct {
	a:       mem.Allocator,
	grant:   ^fr.Grant,
	workers: [fr.MAX_CONCURRENCY]Direct_Worker,
	conversation: ^fr.Call_Agent_Conversation,
}

@(private = "file")
direct_complete :: proc(ctx: rawptr, status: fr.Status, data: []u8) {
	disposition := local.Disposition.Internal
	switch status {
	case .Ok: disposition = .Ok
	case .Failed: disposition = .Failed
	case .Cancelled: disposition = .Cancelled
	case .Timed_Out: disposition = .Timed_Out
	case .Out_Of_Memory: disposition = .Out_Of_Memory
	case .Internal: disposition = .Internal
	}
	local.complete((^local.Slot)(ctx), disposition, data)
}

@(private = "file")
direct_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
	bridge := (^Direct_Bridge)(ctx)
	for &worker in bridge.workers {
		if worker.slot != nil {continue}
		worker.slot = slot
		worker.agent = {
			job      = slot.job,
			effect   = slot.effect,
			grant    = bridge.grant,
			a        = bridge.a,
			complete = direct_complete,
			ctx      = rawptr(slot),
		}
		if !fr.bind_call_worker(bridge.conversation,&worker.agent) || !fr.start_agent_worker(&worker.agent) {
			worker = {}
			return false
		}
		return true
	}
	return false
}

@(private = "file")
direct_join :: proc(ctx: rawptr, slot: ^local.Slot) {
	bridge := (^Direct_Bridge)(ctx)
	for &worker in bridge.workers {
		if worker.slot == slot {
			fr.join_agent_worker(&worker.agent)
			fr.collect_call_event(bridge.conversation,&worker.agent)
			worker = {}
			return
		}
	}
}

@(private = "file")
Call_Run :: struct {
	plan:        ^fp.Plan,
	entry:       fp.Step_Index,
	incoming:    string,
	has_message: bool,
	caps:        fp.Capabilities,
	cfg:         fr.Run_Config,
	facts:       directrun.Call_Facts,
	state:       directrun.State,
	identity:    directrun.Digest,
	prepared:    ^Prepared_Call,
	pins:        Call_Pins,
	conversation: ^callstep.Conversation,
}

@(private = "file")
call_clock :: proc(ctx: rawptr) -> u64 {return phcli.step_now_ms()}

@(private = "file")
call_stopped :: proc(ctx: rawptr) -> bool {return phcli.step_cancelled()}

@(private = "file")
call_live :: proc(ctx: rawptr) -> bool {return lock_call_pins(&(^Call_Run)(ctx).pins)}

@(private = "file")
call_release_live :: proc(ctx: rawptr) -> bool {return unlock_call_pins(&(^Call_Run)(ctx).pins)}

@(private = "file")
receipt_status :: proc "contextless" (s: directrun.Status) -> decide.Status {
	switch s {
	case .None: return .None
	case .Completed: return .Completed
	case .Failed: return .Failed
	case .Cancelled: return .Cancelled
	case .Timed_Out: return .Timed_Out
	}
	return .Failed
}

// The single bounded invocation. Returns only after every worker was joined.
@(private = "file")
call_execute :: proc(ctx: rawptr, remaining_ms: u64, out: []u8) -> callstep.Executed {
	run := (^Call_Run)(ctx)
	facts := run.facts
	facts.elapsed_ms = facts.timeout_ms - min(remaining_ms, facts.timeout_ms)
	facts.cancelled = phcli.step_cancelled()
	verdict: directrun.Verdict
	run.state, verdict = directrun.issue(run.state, run.identity, facts)
	#partial switch verdict {
	case .Issue:
	case .Cancelled: return {status = .Cancelled}
	case .Expired: return {status = .Timed_Out}
	case: return {status = .Failed}
	}

	cfg := run.cfg
	cfg.deadline_ms = remaining_ms
	started := phcli.step_now_ms()
	result: fr.Run_Result
	diagnostic: fp.Diagnostic
	conversation := call_agent_context(run.conversation,run.cfg.run_id,run.entry,run.prepared)
	defer mem.zero_explicit(&conversation,size_of(conversation))
	active := &conversation if run.conversation != nil else nil
	if run.prepared.scenario != nil {
		bridge: Scenario_Driver
		driver := script_driver(&bridge,run.prepared)
		if run.has_message {
			result, diagnostic = local.execute_step(run.plan,run.entry,run.incoming,run.caps,cfg,driver,nil,context.allocator)
		} else {
			result, diagnostic = local.execute(run.plan,run.caps,cfg,driver,nil,context.allocator)
		}
	} else if run.has_message {
		result, diagnostic = phcli.execute_selected(run.plan, run.entry, run.incoming, run.caps, cfg, context.allocator, run.prepared.variant, active)
	} else {
		bridge := Direct_Bridge{a = context.allocator, grant = cfg.grant, conversation = active}
		driver := local.Driver{
			ctx       = &bridge,
			start     = direct_start,
			join      = direct_join,
			wait      = fr.darwin_wait,
			now_ms    = fr.darwin_now_ms,
			cancelled = fr.darwin_cancelled,
			variant   = run.prepared.variant,
		}
		observations: local.Observations
		result, diagnostic = local.execute(run.plan, run.caps, cfg, driver, &observations, context.allocator)
	}

	capture_call_event(run.conversation,active)
	done: callstep.Executed
	status := directrun.Status.Failed
	length := 0
	if diagnostic.code == .None {
		done.issues = result.used
		#partial switch result.code {
		case .None:
			bytes := fr.result_bytes(&result)
			if len(bytes) <= len(out) {
				status, length = .Completed, copy(out, bytes)
			}
		case .Cancelled: status = .Cancelled
		case .Timeout: status = .Timed_Out
		}
		fr.run_result_release(&result)
	}

	joined, settled: bool
	run.state, joined = directrun.join(run.state, CALL_TICKET)
	cancelled := phcli.step_cancelled()
	expired := phcli.step_now_ms() - started >= remaining_ms
	run.state, settled = directrun.settle(run.state, run.identity, CALL_TICKET, status, cancelled, expired)
	done.status = receipt_status(run.state.status) if joined && settled else .Failed
	if done.status == .Completed {done.has_output, done.length = true, length}
	return done
}

// The exit status of a selection failure. Zero means selected.
@(private = "file")
call_selection_failure :: proc(err: catalog.Error, side: string) -> int {
	#partial switch err {
	case .None: return 0
	case .Missing: return fail_direct(2, CALL_COMMAND, "invalid selection", "missing or deleted workflow")
	case .Conflict: return fail_direct(2, CALL_COMMAND, "invalid selection", "stale sequence or changed instance")
	case .Inactive: return fail_direct(2, CALL_COMMAND, "invalid selection", "inactive workflow")
	case .Invalid_Input: return fail_direct(2, CALL_COMMAND, "invalid selection", "authority or binding")
	case .Unauthorized: return fail_direct(1, CALL_COMMAND, "denied")
	}
	return fail_direct(1, CALL_COMMAND, "catalog selection failed", side)
}

@(private = "file")
call_snapshot :: proc(key: directrun.Snapshot_Key) -> catalog.Snapshot {
	return {authority = key.authority, id = key.id, sequence = key.sequence}
}

@(private = "file")
call_inputs :: proc(o: ^directrun.Call_Options) -> (^callstep.Inputs, int) {
	variables, message: Direct_Source
	defer direct_release_source(&variables)
	defer direct_release_source(&message)
	code: int
	if .Variables in o.present {
		variables, code = direct_load_source(CALL_COMMAND, o.values[.Variables], false)
		if code != 0 {return nil, code}
	}
	has_message := .Message_Json in o.present || .Message_File in o.present
	if .Message_Json in o.present {
		message, code = direct_load_source(CALL_COMMAND, o.values[.Message_Json], false)
	} else if .Message_File in o.present {
		message, code = direct_load_source(CALL_COMMAND, o.values[.Message_File], true)
	}
	if code != 0 {return nil, code}
	inputs, err := callstep.prepare_inputs(variables.bytes, .Variables in o.present, message.bytes, has_message, context.allocator)
	if err == .Out_Of_Memory {return nil, fail_direct(1, CALL_COMMAND, "out of memory")}
	if err != .None {
		buf: [48]u8
		return nil, fail_direct(2, CALL_COMMAND, "invalid input", fmt.bprintf(buf[:], "%v", err))
	}
	return inputs, 0
}

workflow_call_main :: proc(args: []string) -> int {
	started := phcli.step_now_ms()
	o, refusal := directrun.parse_workflow_call(args)
	if refusal.code != .None {return fail_direct(2, CALL_COMMAND, directrun.refusal_text(refusal.code), refusal.name)}
	if o.help {
		fr.native_ignore_sigpipe()
		return 0 if pdfcli.write_all(.Out, directrun.CALL_HELP_TEXT) else 1
	}

	// The command-entry deadline covers input, selection, issue and join.
	if !phcli.step_arm() {return fail_direct(1, CALL_COMMAND, "signals unavailable")}
	defer phcli.step_disarm()

	inputs, code := call_inputs(&o)
	if code != 0 {return code}
	defer callstep.release_inputs(inputs)
	set: ph.Input_Set
	for pair in inputs.pairs[:inputs.n_pairs] {
		if ph.input_add_binding(&set, pair.name, pair.value) != .None {return fail_direct(2, CALL_COMMAND, "invalid input", "binding limit")}
	}
	for id in o.dependencies[:o.n_dependencies] {
		if ph.input_add_dependency(&set, id) != .None {return fail_direct(2, CALL_COMMAND, "invalid input", "dependency limit")}
	}
	declared := ph.input_view(&set)

	root, root_ok := catalog_read_root()
	if !root_ok {return fail_direct(1, CALL_COMMAND, "catalog unavailable")}
	defer catalog_close_root(root)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {return fail_direct(1, CALL_COMMAND, "catalog unavailable")}
	opened := true
	defer if opened {_ = catalog.close(&owner)}
	reader := catalog.Caller{principal = "local", read = true}

	// Keep both pins through settlement and all physical joins.
	caller_selection, caller_err := catalog.select_head_plan(&owner, reader, call_snapshot(o.caller_key), context.allocator)
	if code = call_selection_failure(caller_err, "caller"); code != 0 {return code}
	caller := directrun.Identity{key = o.caller_key, revision = caller_selection.revision, instance = caller_selection.instance}
	caller_match := caller_selection.key.id == o.caller_key.id && caller_selection.key.sequence == o.caller_key.sequence
	caller_finished := false
	defer if !caller_finished {_ = catalog.finish(&caller_selection)}

	selection, select_err := catalog.select_head_plan_inputs(&owner, reader, call_snapshot(o.target_key), declared, context.allocator)
	if code = call_selection_failure(select_err, "target"); code != 0 {return code}
	finished := false
	defer if !finished {_ = catalog.finish(&selection)}
	opened = false
	if catalog.close(&owner) != .None {return fail_direct(1, CALL_COMMAND, "catalog close failed")}

	summary, summary_ok := fp.summary(&selection.plan)
	if !summary_ok {return fail_direct(1, CALL_COMMAND, "invalid plan")}
	step, step_ok := fp.step(&selection.plan, summary.entry)
	if !step_ok {return fail_direct(1, CALL_COMMAND, "invalid plan")}
	node, node_ok := fp.node(&selection.plan, step.node)
	if !node_ok {return fail_direct(1, CALL_COMMAND, "invalid plan")}

	// Independent runtime admission of the whole target, untaken paths included.
	authorize := .Authorize_Launch in o.present
	runtime := ph.runtime_caps(authorize, declared)
	if d := catalog.admit_selection(&selection, declared, runtime); d.code != .None {return fail_direct(1, CALL_COMMAND, "denied")}
	if authorize && summary.agents == 0 {return fail_direct(2, CALL_COMMAND, "incomplete launch grant", "no agent step")}

	has_message := inputs.message_kind != .Absent
	if has_message && summary.steps > 1 {
		return fail_direct(2, CALL_COMMAND, "unsupported message", "target has several steps")
	}
	grant: fr.Grant
	cfg := fr.Run_Config{run_id = o.run_id, max_steps = o.max_steps, deadline_ms = o.timeout_ms}
	if authorize {
		// No model option here: the configured claude-code model, before any receipt.
		model, refused := configured_model(.Claude_Code, context.allocator)
		if refused != 0 {return refused}
		grant = {
			executable    = o.values[.Claude],
			working_dir   = o.values[.Workdir],
			home          = o.values[.Home],
			model         = model,
			effort_medium = true,
		}
		if !fr.grant_valid(&grant) {return fail_direct(2, CALL_COMMAND, "incomplete launch grant", "invalid path")}
		cfg.grant = &grant
	}
	if has_message {
		if d := local.check_step(&selection.plan, summary.entry, runtime, cfg); d.code != .None {
			if d.code == .Unsupported {return fail_direct(2, CALL_COMMAND, "unsupported message", "needs wave or question state")}
			return fail_direct(1, CALL_COMMAND, "denied")
		}
	}

	prepared, prepare_exit := prepare_call(CALL_COMMAND, &selection.plan, summary.entry, has_message, {
		variant = o.values[.Prompt_Variant], scenario = o.values[.Mock_Scenario],
		execution = o.values[.Resume_Step_Exec], session = o.values[.Continue_Session],
		save = .Save_Conversation in o.present,
	})
	if prepare_exit != 0 {return prepare_exit}
	defer release_prepared_call(&prepared)
	if !has_message {
		if d := local.check_call(&selection.plan,runtime,cfg); d.code != .None {
			return fail_direct(1,CALL_COMMAND,"denied")
		}
	}
	if !catalog_run_roots_apart(root, o.values[.Store]) {return fail_direct(1, CALL_COMMAND, "receipt store refused")}
	store := catalog_directory(o.values[.Store])
	if store < 0 {return fail_direct(1, CALL_COMMAND, "receipt store refused")}
	defer _ = posix.close(posix.FD(store))

	route: decide.Route
	#partial switch node.kind {
	case .Literal: route = .Literal
	case .Pass: route = .Pass
	case .Fail: route = .Fail
	case .Agent: route = .Agent
	case .Command: return fail_direct(1, CALL_COMMAND, "command steps need a durable run")
	case: return fail_direct(1, CALL_COMMAND, "this step kind needs a durable run")
	}
	if summary.agents > 0 {route = .Agent}

	target := directrun.Identity{key = o.target_key, revision = selection.revision, instance = selection.instance}
	store_root := callstep.Store_Root{fd=store,path=o.values[.Store]}
	binding := decide.Binding{
		authority=o.target_key.authority,workflow=o.target_key.id,sequence=o.target_key.sequence,
		revision=selection.revision,instance=selection.instance,step=step.id,ordinal=u32(summary.entry),node=node.id,route=route,
	}
	caller_binding := decide.Binding{
		authority=o.caller_key.authority,workflow=o.caller_key.id,sequence=o.caller_key.sequence,
		revision=caller_selection.revision,instance=caller_selection.instance,
	}
	conversation: callstep.Conversation
	defer callstep.wipe_conversation(&conversation)
	active, conversation_exit := prepare_call_conversation(CALL_COMMAND,&prepared,store_root,binding,&caller_binding,cfg.grant,&conversation)
	if conversation_exit != 0 {return conversation_exit}
	input_digest := callstep.selector_fingerprint(callstep.fingerprint(inputs,o.dependencies[:o.n_dependencies]),prepared.input)
	identity := directrun.call_fingerprint(caller,target,input_digest)
	binding.input = identity
	facts := directrun.Call_Facts{
		run_right          = true, // the local command line holds the Run right
		caller_live        = true, // selection refuses a head that is not live
		caller_match       = caller_match,
		target_live        = true,
		target_match       = selection.key.id == o.target_key.id && selection.key.sequence == o.target_key.sequence,
		same_authority     = o.caller_key.authority == o.target_key.authority,
		distinct_workflows = o.caller_key.id != o.target_key.id,
		target_admitted    = true,
		route_approved     = summary.agents == 0 || cfg.grant != nil,
		max_steps          = o.max_steps,
		host_max           = directrun.MAX_STEP_BUDGET,
		plan_max           = summary.max_issues,
		timeout_ms         = o.timeout_ms,
	}
	// Refuse before any receipt. Cancel and expiry are sampled by the coordinator.
	#partial switch directrun.issue_verdict(facts, true, 0) {
	case .Issue, .Cancelled, .Expired:
	case: return fail_direct(1, CALL_COMMAND, "denied")
	}
	run := Call_Run{
		plan        = &selection.plan,
		entry       = summary.entry,
		incoming    = callstep.incoming(inputs),
		has_message = has_message,
		caps        = runtime,
		cfg         = cfg,
		facts       = facts,
		identity    = identity,
		prepared    = &prepared,
		conversation = active,
		pins        = {root = root, target = &selection, caller = &caller_selection, inputs = declared},
	}
	reserved: bool
	run.state, reserved = directrun.reserve({}, identity, CALL_TICKET)
	if !reserved {return fail_direct(1, CALL_COMMAND, "denied")}

	receipt_facts := decide.Facts{
		run_right       = facts.run_right,
		admitted        = facts.target_admitted,
		live            = facts.target_live,
		source_match    = facts.target_match,
		route_approved  = facts.route_approved,
		selected_unique = true,
		selected        = u32(summary.entry),
		candidate       = u32(summary.entry),
		max_steps       = facts.max_steps,
		host_max        = facts.host_max,
		plan_max        = facts.plan_max,
		timeout_ms      = facts.timeout_ms,
	}
	executor := callstep.Executor{ctx = &run, now_ms = call_clock, cancelled = call_stopped, run = call_execute, live = call_live, release_live = call_release_live}
	outcome, call_err := callstep.coordinate({
		root = store_root,
		conversation = active,
		run_id = o.run_id,
		binding = binding,
		facts = receipt_facts,
		started_ms = started,
	}, executor, context.allocator)
	defer callstep.release_outcome(&outcome)
	if call_err != .None {
		#partial switch call_err {
		case .Reused: return fail_direct(1, CALL_COMMAND, "run ID already used")
		case .Busy: return fail_direct(1, CALL_COMMAND, "receipt store busy")
		case .Unsafe_Root: return fail_direct(1, CALL_COMMAND, "receipt store refused")
		case .Corrupt: return fail_direct(1, CALL_COMMAND, "receipt readback failed")
		case .Refused: return fail_direct(1, CALL_COMMAND, "denied")
		}
		return fail_direct(1, CALL_COMMAND, "receipt storage failed")
	}
	finished = true
	finish_target := catalog.finish(&selection)
	caller_finished = true
	finish_caller := catalog.finish(&caller_selection)
	if finish_target != .None || finish_caller != .None {return fail_direct(1, CALL_COMMAND, "cleanup failed")}

	exit := 1
	#partial switch outcome.status {
	case .Completed: exit = 0
	case .Cancelled: exit = 130
	case .Timed_Out: exit = 124
	}
	// Without a receipt there is nothing read back to report.
	if !outcome.receipted {
		return fail_direct(exit, CALL_COMMAND, "cancelled" if outcome.status == .Cancelled else "timed out")
	}
	line, line_ok := callstep.report_line(o.run_id, outcome.status, outcome.has_output, callstep.output_bytes(&outcome), context.allocator, outcome.execution)
	if !line_ok {return fail_direct(1, CALL_COMMAND, "output failed")}
	written := pdfcli.write_all(.Out, string(line))
	mem.zero_explicit(raw_data(line), len(line))
	delete(line, context.allocator)
	if !written {return fail_direct(1, CALL_COMMAND, "output failed")}
	return exit
}
