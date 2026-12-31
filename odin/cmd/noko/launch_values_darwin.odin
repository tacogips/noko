#+build darwin
package main

import "core:mem"
import "core:time"
import dr "../../directrun"
import lv "../../launchvalues"
import rh "../../runhost"

@(private)
Launch_Bindings :: struct {
	documents: [dr.MAX_BINDINGS + 2]lv.Document,
	count: int,
	fields: [dr.MAX_BINDINGS]struct { name: string, value: lv.Value, raw_text: string },
	members: int,
	present: bool,
}

@(private)
release_launch_bindings :: proc(b: ^Launch_Bindings) {
	for &doc in b.documents[:b.count] {lv.release(&doc)}
	b^ = {}
}

@(private)
merge_launch_binding :: proc(b: ^Launch_Bindings, name: string, value: lv.Value, raw_text := "") -> bool {
	for &field in b.fields[:b.members] {
		if field.name == name {
			field.value, field.raw_text = value, raw_text
			return true
		}
	}
	if b.members == len(b.fields) {return false}
	b.fields[b.members] = {name, value, raw_text}
	b.members += 1
	return true
}

@(private)
launch_option_error :: proc(err: lv.Error) -> int {
	if err == .Out_Of_Memory {return direct_memory_failure()}
	return fail_direct(2, RUN_COMMAND, "invalid input", "launch values")
}

@(private)
add_launch_object :: proc(b: ^Launch_Bindings, bytes: []u8, a: mem.Allocator) -> lv.Error {
	doc, err := lv.parse(bytes, a)
	if err != .None {return err}
	b.documents[b.count] = doc
	b.count += 1
	object := lv.root(&b.documents[b.count - 1])
	if lv.kind(object) != .Object {return .Invalid}
	b.present = true
	cursor: u32
	for {
		key, value, more := lv.next(object, &cursor)
		if !more {return .None}
		if !merge_launch_binding(b, key, value) {return .Limit}
	}
}

@(private)
load_launch_variables :: proc(o: ^dr.Run_Options, out: ^lv.Document, a: mem.Allocator,
                              deadline: time.Tick, stop: proc() -> bool) -> int {
	bindings: Launch_Bindings
	defer release_launch_bindings(&bindings)
	total := 0
	for option in ([?]dr.Option{.Variables, .Variables_File}) {
		if option not_in o.present {continue}
		source, code := direct_load_source(RUN_COMMAND, o.values[option], option == .Variables_File, deadline, stop)
		if code != 0 {return code}
		defer direct_release_source(&source)
		fits: bool
		total, fits = dr.add_raw(total, len(source.bytes))
		if !fits {return launch_option_error(.Limit)}
		if error := add_launch_object(&bindings, source.bytes, a); error != .None {return launch_option_error(error)}
	}
	for pair in o.vars[:o.n_vars] {
		if (stop != nil && stop()) || (deadline != {} && time.tick_diff(time.tick_now(), deadline) <= 0) {return 1}
		fits: bool
		total, fits = dr.add_raw(total, len(pair))
		if !fits {return launch_option_error(.Limit)}
		name, value, ok := dr.split_var(pair)
		if !ok {return launch_option_error(.Invalid)}
		doc, error := lv.parse(transmute([]u8)value, a)
		item: lv.Value
		#partial switch error {
		case .None:
			bindings.documents[bindings.count] = doc
			bindings.count += 1
			item = lv.root(&bindings.documents[bindings.count - 1])
		case .Invalid:
			// Plain KEY=VALUE supplies text. Structured spelling must parse.
			for c in transmute([]u8)value {
				if c == ' ' || c == '\t' || c == '\r' || c == '\n' {continue}
				if c == '"' || c == '{' || c == '[' {return launch_option_error(.Invalid)}
				break
			}
		case: return launch_option_error(error)
		}
		bindings.present = true
		if !merge_launch_binding(&bindings, name, item, value) {return launch_option_error(.Limit)}
	}
	if !bindings.present {return 0}
	buffer, alloc := make([]u8, lv.MAX_BYTES, a)
	if alloc != nil {return direct_memory_failure()}
	defer {
		mem.zero_slice(buffer)
		delete(buffer, a)
	}
	w := lv.Writer{buffer = buffer}
	if !lv.write(&w, "{") {return launch_option_error(.Limit)}
	for field, i in bindings.fields[:bindings.members] {
		if i > 0 && !lv.write(&w, ",") {return launch_option_error(.Limit)}
		if !lv.write_text(&w, field.name) || !lv.write(&w, ":") {return launch_option_error(.Limit)}
		ok := lv.write_text(&w, field.raw_text) if lv.kind(field.value) == .Absent else lv.write_value(&w, field.value)
		if !ok {return launch_option_error(.Limit)}
	}
	if !lv.write(&w, "}") {return launch_option_error(.Limit)}
	doc, error := lv.parse(buffer[:w.used], a)
	if error != .None {return launch_option_error(error)}
	out^ = doc
	return 0
}

@(private)
load_launch_options :: proc(o: ^dr.Run_Options, req: rh.Request, variables, patches: ^lv.Document, a: mem.Allocator,
                            deadline: time.Tick = {}, stop: proc() -> bool = nil) -> (lv.Options, int) {
	if code := load_launch_variables(o, variables, a, deadline, stop); code != 0 {return {}, code}
	opt := lv.Options{
		entry = o.values[.Entry_Step], deadline_ms = req.deadline_ms, max_steps = o.max_steps,
		variables = lv.root(variables),
	}
	if .Node_Patch in o.present {
		doc, error := lv.parse(transmute([]u8)o.values[.Node_Patch], a)
		if error != .None {return {}, launch_option_error(error)}
		patches^ = doc
		opt.patches = lv.root(patches)
		if lv.kind(opt.patches) != .Object {return {}, launch_option_error(.Invalid)}
	}
	concurrency, _ := dr.bounded_decimal(o.values[.Max_Concurrency], 256)
	loops, _ := dr.bounded_decimal(o.values[.Max_Loop_Iterations], dr.MAX_STEP_BUDGET)
	timeout, _ := dr.bounded_decimal(o.values[.Default_Timeout_Ms], dr.MAX_TIMEOUT_MS)
	opt.concurrency, opt.loop_iterations, opt.step_timeout_ms = u32(concurrency), u32(loops), timeout
	if .Disable_Default_Loop_Guard in o.present {opt.disable_guard = o.values[.Disable_Default_Loop_Guard] == "true"}
	return opt, 0
}

@(private)
direct_effective_run :: proc(o: ^dr.Run_Options, tail: []string, completed: ^bool = nil) -> int {
	req, kind := rh.parse_request(RUN_COMMAND, tail)
	if kind != .Ok {return fail_direct(2, RUN_COMMAND, "invalid arguments")}
	a := context.allocator
	variables, patches: lv.Document
	defer lv.release(&variables)
	defer lv.release(&patches)
	options, code := load_launch_options(o, req, &variables, &patches, a)
	if code != 0 {return code}
	frozen: rh.Effective_Launch
	defer rh.effective_release(&frozen)
	intent, error := rh.launch_prepare_effective(req, options, &frozen, false, a)
	if error != "" {return fail_direct(1, RUN_COMMAND, error)}
	return rh.effective_main(&intent, a, completed)
}
