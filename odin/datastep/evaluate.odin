package datastep

import "core:mem"

@(private)
config_key :: proc "contextless" (op: Op, key: string) -> bool {
	switch op {
	case .Compose: return key == "payload" || key == "jsonSchema"
	case .Transform: return key == "input" || key == "steps" || key == "jsonSchema"
	case .Select: return key == "items" || key == "whereAll" || key == "sortBy" || key == "limit"
	case .Batch:
		switch key {
		case "items", "size", "minItems", "maxItems", "uniqueBy", "jsonSchema", "context", "maxBatchBytes",
		     "bindItems":
			return true
		}
	case .Gather:
		switch key {
		case "join", "groupId", "selectedIdsFrom", "jsonSchema", "allowPartial": return true
		}
	case .Record_Manifest: return key == "action" || key == "value" || key == "postprocess"
	case .Utterance_Match: return key == "options" || key == "context"
	case .Progress_Tracker:
		switch key {
		case "mode", "maximumTurns", "event", "state", "baseline", "items", "budgetAvailable": return true
		}
	case .Time_Signal: return key == "intervalMinutes"
	}
	return false
}

// The configuration must be one object with only the operation's members.
@(private)
config_shape :: proc(w: ^Work, op: Op, text: string) -> (config: ^Value, r: Reason) {
	if op_id(op) == "" {return nil, .Config}
	if len(text) > MAX_CONFIG_BYTES {return nil, .Limit}
	v, pr := parse_json(w, text)
	if pr == .Input {return nil, .Config}
	if pr != .None {return nil, pr}
	if v.kind != .Object {return nil, .Config}
	for m in v.members {
		if !config_key(op, m.key) {return nil, .Config}
	}
	has := proc(v: ^Value, key: string) -> bool {
		_, ok := member(v, key)
		return ok
	}
	complete := true
	switch op {
	case .Compose: complete = has(v, "payload")
	case .Transform: complete = has(v, "input") && has(v, "steps")
	case .Select: complete = has(v, "items")
	case .Batch: complete = has(v, "items")
	case .Gather: complete = has(v, "groupId")
	case .Record_Manifest: complete = has(v, "action") && has(v, "value")
	case .Utterance_Match: complete = has(v, "options")
	case .Progress_Tracker: complete = has(v, "mode")
	case .Time_Signal:
	}
	if !complete {return nil, .Config}
	return v, .None
}

// Renders every member but jsonSchema against the input.
@(private)
render_config :: proc(w: ^Work, config, input: ^Value) -> (result: ^Value, r: Reason) {
	members, err := make([]Member, len(config.members), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for m, i in config.members {
		value := m.value
		if m.key != "jsonSchema" {value = render(w, m.value, input) or_return}
		if value.height > MAX_VALUE_DEPTH {return nil, .Limit}
		members[i] = {m.key, value}
	}
	out := mk_object(w, members) or_return
	if out.size > w.limits.value_bytes {return nil, .Limit}
	return out, .None
}

// The join of a gather, built from the runner's records only (design section 6).
@(private)
build_join :: proc(w: ^Work, source: Join_Source, engine: string) -> (result: ^Value, r: Reason) {
	if len(engine) > w.limits.join_bytes {return nil, .Limit}
	outputs, orr := parse_json(w, engine)
	if orr == .Input {return nil, .Join}
	if orr != .None {return nil, orr}
	if outputs.kind != .Array || len(outputs.items) != len(source.items) || len(source.items) > MAX_ROWS {
		return nil, .Join
	}
	stored, srr := parse_json(w, source.source)
	if srr == .Input {return nil, .Receipt}
	if srr != .None {return nil, srr}
	receipt, has := member(stored, "receipt")
	if !has {return nil, .Receipt}
	branches, err := make([]^Value, len(source.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for text, i in source.items {
		item, ir := parse_json(w, text)
		if ir == .Input {return nil, .Join}
		if ir != .None {return nil, ir}
		output := outputs.items[i]
		if output.kind != .String {return nil, .Join}
		// The worker text is JSON when it parses, else one string.
		parsed, pr := parse_json(w, output.text)
		if pr == .None {
			output = parsed
		} else if pr != .Input {
			return nil, pr
		}
		index := mk_int(w, i) or_return
		status := mk_string(w, "completed") or_return
		branches[i] = object_of(w, {{"index", index}, {"item", item}, {"output", output}, {"status", status}}) or_return
	}
	complete := mk_bool(w, true) or_return
	list := mk_array(w, branches) or_return
	group := mk_string(w, source.group) or_return
	return object_of(w, {{"allBranchesCompleted", complete}, {"branches", list}, {"context", receipt}, {"groupId", group}})
}

@(private)
run_operation :: proc(w: ^Work, req: Request) -> (result: ^Value, r: Reason) {
	if stopped(w) {return nil, .Cancelled}
	config := config_shape(w, req.op, req.config) or_return
	if req.op == .Time_Signal && req.input_as != .Json {return nil, .Config}
	if req.op >= .Record_Manifest && len(req.input) > w.limits.value_bytes {return nil, .Limit}
	source, joined := req.join.?
	if (req.op == .Gather) != joined {return nil, .Join}
	input: ^Value
	switch {
	case req.op == .Gather:
		input = build_join(w, source, req.input) or_return
	case req.input_as == .Text:
		if len(req.input) > w.limits.value_bytes {return nil, .Limit}
		if !valid_utf8(req.input) {return nil, .Input}
		input = mk_string(w, req.input) or_return
	case:
		v, pr := parse_json(w, req.input)
		if pr != .None {return nil, pr}
		input = v
	}
	if req.op == .Time_Signal {return op_time_signal(w, config, input)}
	rendered := render_config(w, config, input) or_return
	switch req.op {
	case .Time_Signal: return nil, .Config
	case .Record_Manifest: return op_record_manifest(w, rendered)
	case .Utterance_Match: return op_utterance_match(w, rendered)
	case .Progress_Tracker: return op_progress_tracker(w, rendered)
	case .Compose: result = op_compose(w, rendered) or_return
	case .Transform: result = op_transform(w, rendered) or_return
	case .Select: result = op_select(w, rendered) or_return
	case .Batch: result = op_batch(w, rendered) or_return
	case .Gather:
		// A stated join must be the runner's, byte for byte in canonical form.
		if stated, has := member(rendered, "join"); has {
			a := canonical_bytes(w, stated) or_return
			b := canonical_bytes(w, input) or_return
			if a != b {return nil, .Join}
		}
		result = op_gather(w, rendered, input) or_return
	}
	if schema, has := member(rendered, "jsonSchema"); has {
		check_schema(w, schema) or_return
		good := validate_schema(w, schema, result) or_return
		if !good {return nil, .Schema}
	}
	return result, .None
}

// Writes the result into out. n is 0 unless reason is None. A result longer
// than out is Limit. Every allocation is released before the return.
evaluate :: proc(r: Request, out: []u8, a: mem.Allocator) -> (n: int, reason: Reason) {
	return evaluate_with(r, out, a, default_limits())
}

@(private)
evaluate_with :: proc(r: Request, out: []u8, a: mem.Allocator, limits: Limits) -> (int, Reason) {
	w: Work
	work_begin(&w, a, r.stop, limits)
	defer work_end(&w)
	v, reason := run_operation(&w, r)
	if reason != .None {return 0, reason}
	if r.op >= .Record_Manifest {
		if why := tick_bytes(&w, v.size); why != .None {return 0, why}
	}
	if stopped(&w) {return 0, .Cancelled}
	if v.size > limits.value_bytes || v.height > MAX_VALUE_DEPTH {return 0, .Limit}
	n, fits := write_value(v, out)
	if !fits {return 0, .Limit}
	return n, .None
}

// Checks the parts of a configuration that hold no template with the functions
// evaluate uses, and the template syntax of the rest.
@(private)
check_member :: proc(w: ^Work, op: Op, name: string, v: ^Value) -> (r: Reason) {
	if has_template(v) {return .None}
	#partial switch op {
	case .Compose:
		if v.kind != .Object {return .Shape}
		if v.size > w.limits.value_bytes {return .Limit}
	case .Transform:
		check_keys(w, v) or_return
		if name == "steps" {
			compile_steps(w, v) or_return
		} else if v.size > w.limits.transform_bytes {
			return .Limit
		}
	case .Select:
		switch name {
		case "items":
			if v.kind != .Array || len(v.items) > MAX_ROWS {return .Shape}
		case "limit":
			n, ok := value_int(v)
			if !ok || n < 0 || n > MAX_ROWS {return .Config}
		case "whereAll", "sortBy":
			if v.kind != .Array || len(v.items) > MAX_SPECS {return .Config}
			for item in v.items {
				if name == "whereAll" {
					compile_condition(w, item) or_return
				} else {
					compile_order(w, item) or_return
				}
			}
		}
	case .Batch:
		switch name {
		case "items":
			if v.kind != .Array {return .Shape}
		case "size", "maxBatchBytes", "minItems", "maxItems":
			low := 0
			high := MAX_ROWS
			switch name {
			case "size": low = 1
			case "maxBatchBytes": low, high = 2, MAX_VALUE_BYTES
			}
			n, ok := plain_uint(v)
			if !ok || n < low || n > high {return .Config}
		case "uniqueBy":
			identity_key(v) or_return
		case "bindItems":
			if v.kind != .True && v.kind != .False {return .Config}
		}
	case .Gather:
		switch name {
		case "groupId": group_id(v) or_return
		case "selectedIdsFrom": selection_pointer(w, v) or_return
		case "allowPartial":
			if v.kind != .True && v.kind != .False {return .Config}
		}
	}
	return .None
}

// Relations between members that are all literals.
@(private)
check_relations :: proc(op: Op, config: ^Value) -> Reason {
	if op != .Batch {return .None}
	low, has_low := member(config, "minItems")
	high, has_high := member(config, "maxItems")
	if has_low && has_high && !has_template(low) && !has_template(high) {
		a, ok1 := plain_uint(low)
		b, ok2 := plain_uint(high)
		if ok1 && ok2 && a > b {return .Config}
	}
	bind, has_bind := member(config, "bindItems")
	if _, has_key := member(config, "uniqueBy"); has_bind && bind.kind == .True && !has_key {return .Config}
	return .None
}

// Run when a plan is compiled: a bad configuration is refused before any run.
check_config :: proc(op: Op, config: string, a: mem.Allocator) -> Reason {
	w: Work
	work_begin(&w, a, {}, default_limits())
	defer work_end(&w)
	return check_parsed(&w, op, config)
}

@(private)
check_parsed :: proc(w: ^Work, op: Op, text: string) -> (r: Reason) {
	config := config_shape(w, op, text) or_return
	if op == .Time_Signal {
		_, why := time_interval(w, config)
		return why
	}
	for m in config.members {
		if m.key == "jsonSchema" {
			check_schema(w, m.value) or_return
			continue
		}
		check_templates(m.value) or_return
		check_member(w, op, m.key, m.value) or_return
	}
	#partial switch op {
	case .Record_Manifest: return check_record_manifest(w, config)
	case .Utterance_Match: return check_utterance_match(w, config)
	case .Progress_Tracker: return check_progress_tracker(w, config)
	}
	return check_relations(op, config)
}
