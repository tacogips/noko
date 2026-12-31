package main

// `noko call-step <workflow> <step-id>` (docs/migration/noko-catalog-single-step.md).
// Composition only: the catalog selects and admits, callstep bounds inputs and
// keeps the receipt, planhost/cli runs the one step. Diagnostics are fixed text
// and never carry supplied payloads, paths or child errors.

import catalog "../../catalog"
import callstep "../../callstep"
import decide "../../callstep/decide"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import phcli "../../planhost/cli"
import "core:fmt"
import "core:mem"
import "core:sys/posix"


@(private = "file")
fail_call :: proc(exit: int, category: string, detail: string = "") -> int {
	buf: [160]u8
	line := fmt.bprintf(buf[:], "noko: call-step %s%s%s\n", category, ": " if detail != "" else "", detail)
	_ = pdfcli.write_all(.Err, line)
	return exit
}

@(private = "file")
usage_category :: proc(code: callstep.Usage_Code) -> string {
	switch code {
	case .None: return ""
	case .Invalid_Argument: return "invalid arguments"
	case .Missing_Value: return "missing value"
	case .Repeated: return "repeated option"
	case .Unknown: return "unknown option"
	case .Unsupported: return "unsupported option"
	case .Conflict: return "conflicting options"
	case .Out_Of_Range: return "value out of range"
	case .Missing_Required: return "missing required option"
	case .Partial_Grant: return "incomplete launch grant"
	}
	return "usage"
}

// Inline text is borrowed from argv. File text is owned and wiped.
@(private = "file")
Source :: struct {
	bytes: []u8,
	owned: bool,
}

@(private = "file")
release_source :: proc(s: ^Source) {
	if s.owned && s.bytes != nil {
		mem.zero_explicit(raw_data(s.bytes), len(s.bytes))
		delete(s.bytes, context.allocator)
	}
	s^ = {}
}

@(private = "file")
load_source :: proc(value: string, file: bool) -> (Source, int) {
	path := value
	if !file {
		if len(value) == 0 || value[0] != '@' {return {bytes = transmute([]u8)value}, 0}
		path = value[1:]
	}
	project := catalog_project_directory()
	if project < 0 {return {}, fail_call(1, "project root unavailable")}
	defer _ = posix.close(posix.FD(project))
	bytes, err := catalog.read_input_file(project, path, nil, context.allocator)
	if err == .Out_Of_Memory {return {}, fail_call(1, "out of memory")}
	if err != .None {return {}, fail_call(2, "invalid input", "unreadable or unsafe file")}
	return {bytes = bytes, owned = true}, 0
}

@(private = "file")
load_inputs :: proc(o: ^callstep.Options) -> (^callstep.Inputs, int) {
	variables, message: Source
	defer release_source(&variables)
	defer release_source(&message)
	code: int
	if .Variables in o.present {
		variables, code = load_source(o.values[.Variables], false)
		if code != 0 {return nil, code}
	}
	has_message := .Message_Json in o.present || .Message_File in o.present
	if .Message_Json in o.present {
		message, code = load_source(o.values[.Message_Json], false)
	} else if .Message_File in o.present {
		message, code = load_source(o.values[.Message_File], true)
	}
	if code != 0 {return nil, code}
	inputs, err := callstep.prepare_inputs(variables.bytes, .Variables in o.present, message.bytes, has_message, context.allocator)
	if err == .Out_Of_Memory {return nil, fail_call(1, "out of memory")}
	if err != .None {
		buf: [48]u8
		return nil, fail_call(2, "invalid input", fmt.bprintf(buf[:], "%v", err))
	}
	return inputs, 0
}

@(private = "file")
Step_Run :: struct {
	plan:     ^fp.Plan,
	ordinal:  fp.Step_Index,
	incoming: string,
	caps:     fp.Capabilities,
	cfg:      fr.Run_Config,
	prepared: ^Prepared_Call,
	pins: Call_Pins,
	conversation: ^callstep.Conversation,
}

@(private = "file")
step_clock :: proc(ctx: rawptr) -> u64 {return phcli.step_now_ms()}

@(private = "file")
step_stopped :: proc(ctx: rawptr) -> bool {return phcli.step_cancelled()}

@(private = "file")
step_live :: proc(ctx: rawptr) -> bool {return lock_call_pins(&(^Step_Run)(ctx).pins)}

@(private = "file")
step_release_live :: proc(ctx: rawptr) -> bool {return unlock_call_pins(&(^Step_Run)(ctx).pins)}

@(private = "file")
step_execute :: proc(ctx: rawptr, remaining_ms: u64, out: []u8) -> callstep.Executed {
	run := (^Step_Run)(ctx)
	cfg := run.cfg
	cfg.deadline_ms = remaining_ms
	result: fr.Run_Result
	diagnostic: fp.Diagnostic
	conversation := call_agent_context(run.conversation,run.cfg.run_id,run.ordinal,run.prepared)
	defer mem.zero_explicit(&conversation,size_of(conversation))
	active := &conversation if run.conversation != nil else nil
	if run.prepared.scenario != nil {
		bridge: Scenario_Driver
		result, diagnostic = local.execute_step(run.plan,run.ordinal,run.incoming,run.caps,cfg,
			script_driver(&bridge,run.prepared),nil,context.allocator)
	} else {
		result, diagnostic = phcli.execute_selected(run.plan,run.ordinal,run.incoming,run.caps,cfg,context.allocator,run.prepared.variant,active)
	}
	capture_call_event(run.conversation,active)
	if diagnostic.code != .None {return {status = .Failed}}
	defer fr.run_result_release(&result)
	done := callstep.Executed{status = .Failed, issues = result.used}
	#partial switch result.code {
	case .None:
		bytes := fr.result_bytes(&result)
		if len(bytes) <= len(out) {
			done.status, done.has_output, done.length = .Completed, true, copy(out, bytes)
		}
	case .Cancelled:
		done.status = .Cancelled
	case .Timeout:
		done.status = .Timed_Out
	}
	return done
}

call_step_main :: proc(args: []string) -> int {
	started := phcli.step_now_ms()
	options, usage := callstep.parse(args)
	if usage.code != .None {return fail_call(2, usage_category(usage.code), usage.name)}
	if options.help {
		return 0 if pdfcli.write_all(.Out, callstep.HELP_TEXT) else 1
	}
	key, key_ok := catalog.cli_snapshot(options.values[.Expected])
	if !key_ok {return fail_call(2, "invalid selection", "expected snapshot")}
	if key.id != options.workflow {return fail_call(2, "invalid selection", "workflow does not match expected snapshot")}

	// The command-entry deadline covers input, selection, issue and join.
	if !phcli.step_arm() {return fail_call(1, "signals unavailable")}
	defer phcli.step_disarm()

	inputs, code := load_inputs(&options)
	if code != 0 {return code}
	defer callstep.release_inputs(inputs)

	set: ph.Input_Set
	for pair in inputs.pairs[:inputs.n_pairs] {
		if ph.input_add_binding(&set, pair.name, pair.value) != .None {return fail_call(2, "invalid input", "binding limit")}
	}
	for id in options.dependencies[:options.n_dependencies] {
		if ph.input_add_dependency(&set, id) != .None {return fail_call(2, "invalid input", "dependency limit")}
	}
	declared := ph.input_view(&set)

	root, root_ok := catalog_read_root()
	if !root_ok {return fail_call(1, "catalog unavailable")}
	defer catalog_close_root(root)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {return fail_call(1, "catalog unavailable")}
	selection, select_err := catalog.select_head_plan_inputs(&owner, catalog.Caller{principal = "local", read = true}, key, declared, context.allocator)
	close_err := catalog.close(&owner)
	if select_err != .None {
		#partial switch select_err {
		case .Missing: return fail_call(2, "invalid selection", "missing or deleted workflow")
		case .Conflict: return fail_call(2, "invalid selection", "stale sequence or changed instance")
		case .Invalid_Input: return fail_call(2, "invalid selection", "authority or binding")
		case .Unauthorized: return fail_call(1, "denied")
		}
		return fail_call(1, "catalog selection failed")
	}
	finished := false
	defer if !finished {_ = catalog.finish(&selection)}
	if close_err != .None {return fail_call(1, "catalog close failed")}

	ordinal, found := fp.find_step(&selection.plan, options.step)
	if !found {return fail_call(2, "invalid selection", "unknown step")}
	summary, summary_ok := fp.summary(&selection.plan)
	step, step_ok := fp.step(&selection.plan, ordinal)
	if !summary_ok || !step_ok {return fail_call(1, "invalid plan")}
	node, node_ok := fp.node(&selection.plan, step.node)
	if !node_ok {return fail_call(1, "invalid plan")}

	// Independent runtime admission of the whole plan, untaken paths included.
	runtime := ph.runtime_caps(options.authorize, declared)
	if d := catalog.admit_selection(&selection, declared, runtime); d.code != .None {return fail_call(1, "denied")}
	if options.authorize && summary.agents == 0 {return fail_call(2, "incomplete launch grant", "no agent step")}

	grant: fr.Grant
	cfg := fr.Run_Config{run_id = options.run_id, max_steps = options.max_steps, deadline_ms = options.timeout_ms}
	if options.authorize {
		// No model option here: the configured claude-code model, before any store.
		model, refused := configured_model(.Claude_Code, context.allocator)
		if refused != 0 {return refused}
		grant = {
			executable    = options.values[.Claude],
			working_dir   = options.values[.Workdir],
			home          = options.values[.Home],
			model         = model,
			effort_medium = true,
		}
		cfg.grant = &grant
	}
	if d := local.check_step(&selection.plan, ordinal, runtime, cfg); d.code != .None {
		#partial switch d.code {
		case .Unsupported: return fail_call(2, "unsupported step", "needs wave or question state")
		case .Usage: return fail_call(2, "incomplete launch grant", "invalid path")
		}
		return fail_call(1, "denied")
	}

	prepared, prepare_exit := prepare_call("call-step", &selection.plan, ordinal, true, {
		variant = options.values[.Prompt_Variant], scenario = options.values[.Mock_Scenario],
		execution = options.values[.Resume_Step_Exec], session = options.values[.Continue_Session],
		save = .Save_Conversation in options.present,
	})
	if prepare_exit != 0 {return prepare_exit}
	defer release_prepared_call(&prepared)
	if !catalog_run_roots_apart(root, options.values[.Store]) {return fail_call(1, "receipt store refused")}
	store := catalog_directory(options.values[.Store])
	if store < 0 {return fail_call(1, "receipt store refused")}
	defer _ = posix.close(posix.FD(store))

	route: decide.Route
	#partial switch node.kind {
	case .Literal: route = .Literal
	case .Pass: route = .Pass
	case .Fail: route = .Fail
	case .Agent: route = .Agent
	case .Command: return fail_call(1, "command steps need a durable run")
	case: return fail_call(1, "this step kind needs a durable run")
	}
	binding := decide.Binding {
		authority = key.authority,
		workflow  = key.id,
		sequence  = key.sequence,
		revision  = selection.revision,
		instance  = selection.instance,
		step      = options.step,
		ordinal   = u32(ordinal),
		node      = node.id,
		route     = route,
		input     = callstep.fingerprint(inputs, options.dependencies[:options.n_dependencies]),
	}
	store_root := callstep.Store_Root{fd=store,path=options.values[.Store]}
	conversation: callstep.Conversation
	defer callstep.wipe_conversation(&conversation)
	active, conversation_exit := prepare_call_conversation("call-step",&prepared,store_root,binding,nil,cfg.grant,&conversation)
	if conversation_exit != 0 {return conversation_exit}
	binding.input = callstep.selector_fingerprint(binding.input,prepared.input)
	facts := decide.Facts {
		run_right       = true, // the local command line holds the Run right
		admitted        = true,
		live            = true, // selection refuses a head that is not live
		source_match    = selection.key.id == key.id && selection.key.sequence == key.sequence,
		route_approved  = route != .Agent || cfg.grant != nil,
		selected_unique = true, // the compiler rejects duplicate step IDs
		selected        = u32(ordinal),
		candidate       = u32(ordinal),
		max_steps       = options.max_steps,
		host_max        = callstep.MAX_STEP_BUDGET,
		plan_max        = summary.max_issues,
		timeout_ms      = options.timeout_ms,
	}
	run := Step_Run{plan = &selection.plan, ordinal = ordinal, incoming = callstep.incoming(inputs), caps = runtime, cfg = cfg, prepared = &prepared, conversation = active, pins = {root = root, target = &selection, inputs = declared}}
	executor := callstep.Executor{ctx = &run, now_ms = step_clock, cancelled = step_stopped, run = step_execute, live = step_live, release_live = step_release_live}
	outcome, call_err := callstep.coordinate({
		root = store_root,
		conversation = active,
		run_id = options.run_id,
		binding = binding,
		facts = facts,
		started_ms = started,
	}, executor, context.allocator)
	defer callstep.release_outcome(&outcome)
	if call_err != .None {
		#partial switch call_err {
		case .Reused: return fail_call(1, "run ID already used")
		case .Busy: return fail_call(1, "receipt store busy")
		case .Unsafe_Root: return fail_call(1, "receipt store refused")
		case .Corrupt: return fail_call(1, "receipt readback failed")
		case .Refused: return fail_call(1, "denied")
		}
		return fail_call(1, "receipt storage failed")
	}
	finished = true
	if catalog.finish(&selection) != .None {return fail_call(1, "cleanup failed")}

	#partial switch outcome.status {
	case .Cancelled: return fail_call(130, "cancelled")
	case .Timed_Out: return fail_call(124, "timed out")
	}
	line, line_ok := callstep.report_line(options.run_id, outcome.status, outcome.has_output, callstep.output_bytes(&outcome), context.allocator, outcome.execution)
	if !line_ok {return fail_call(1, "output failed")}
	written := pdfcli.write_all(.Out, string(line))
	mem.zero_explicit(raw_data(line), len(line))
	delete(line, context.allocator)
	if !written {return fail_call(1, "output failed")}
	if outcome.status != .Completed {return fail_call(1, "step failed")}
	return 0
}
