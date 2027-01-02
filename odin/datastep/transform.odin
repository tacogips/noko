package datastep

import "core:slice"

@(private)
MAX_TRANSFORM_STEPS :: 32

@(private)
Step_Kind :: enum u8 {Pick, Project, Map, Filter, Unique, Take}

@(private)
Source :: struct {
	name:     string,
	path:     Pointer,
	literal:  ^Value, // set: the path is unused
	fallback: ^Value, // nil: null
}

@(private)
Transform_Step :: struct {
	kind:    Step_Kind,
	path:    Pointer, // Pick, Filter, Unique
	equals:  ^Value, // Filter
	count:   int, // Take
	project: []Selection,
	fields:  []Source, // Map, byte order of the names
}

@(private)
compile_source :: proc(w: ^Work, name: string, v: ^Value) -> (s: Source, r: Reason) {
	s.name = name
	if v.kind == .String {
		s.path = pointer_value(w, v) or_return
		return s, .None
	}
	if v.kind != .Object {return {}, .Config}
	if literal, ok := member(v, "literal"); ok && len(v.members) == 1 {
		s.literal = literal
		return s, .None
	}
	for m in v.members {
		if m.key != "path" && m.key != "default" {return {}, .Config}
	}
	path, ok := member(v, "path")
	if !ok {return {}, .Config}
	s.path = pointer_value(w, path) or_return
	if fallback, has := member(v, "default"); has {s.fallback = fallback}
	return s, .None
}

@(private)
compile_step :: proc(w: ^Work, v: ^Value) -> (s: Transform_Step, r: Reason) {
	if v.kind != .Object || len(v.members) != 1 {return {}, .Config}
	name, arg := v.members[0].key, v.members[0].value
	switch name {
	case "pick":
		s.kind = .Pick
		s.path = pointer_value(w, arg) or_return
	case "project":
		s.kind = .Project
		s.project = compile_projection(w, arg, 0) or_return
	case "map":
		if arg.kind != .Object || len(arg.members) > MAX_FIELDS {return {}, .Config}
		s.kind = .Map
		fields, err := make([]Source, len(arg.members), w.a)
		if err != nil {return {}, .Out_Of_Memory}
		for m, i in arg.members {fields[i] = compile_source(w, m.key, m.value) or_return}
		s.fields = fields
	case "filter":
		if arg.kind != .Object || len(arg.members) != 2 {return {}, .Config}
		path, has_path := member(arg, "path")
		equals, has_equals := member(arg, "equals")
		if !has_path || !has_equals {return {}, .Config}
		s.kind = .Filter
		s.path = pointer_value(w, path) or_return
		s.equals = equals
	case "unique":
		s.kind = .Unique
		s.path = pointer_value(w, arg) or_return
	case "take":
		n, ok := value_int(arg)
		if !ok || n < 0 || n > MAX_ROWS {return {}, .Config}
		s.kind, s.count = .Take, int(n)
	case:
		return {}, .Config
	}
	return s, .None
}

@(private)
compile_steps :: proc(w: ^Work, steps: ^Value) -> (out: []Transform_Step, r: Reason) {
	if steps.size > w.limits.transform_bytes || steps.height > MAX_VALUE_DEPTH {return nil, .Limit}
	if steps.kind != .Array || len(steps.items) > MAX_TRANSFORM_STEPS {return nil, .Config}
	list, err := make([]Transform_Step, len(steps.items), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for v, i in steps.items {list[i] = compile_step(w, v) or_return}
	return list, .None
}

// One "unique" key of one row. Integers and strings never compare equal.
@(private)
Distinct :: struct {
	is_string: bool,
	number:    i64,
	text:      string, // NFD
	index:     int,
}

@(private)
distinct_less :: proc(a, b: Distinct) -> bool {
	if a.is_string != b.is_string {return b.is_string}
	if a.number != b.number {return a.number < b.number}
	if a.text != b.text {return a.text < b.text}
	return a.index < b.index
}

// keep[i] is true for the first row of each key.
@(private)
first_rows :: proc(w: ^Work, items: []^Value, path: Pointer, keep: []bool) -> (r: Reason) {
	keys, err := make([]Distinct, len(items), w.a)
	if err != nil {return .Out_Of_Memory}
	for item, i in items {
		tick(w) or_return
		v, found := lookup(w, item, path, true) or_return
		if !found {return .Missing}
		keys[i].index = i
		#partial switch v.kind {
		case .String:
			keys[i].is_string = true
			keys[i].text = value_nfd(w, v) or_return
		case .Number:
			n, ok := value_int(v)
			if !ok {return .Shape}
			keys[i].number = n
		case:
			return .Shape
		}
	}
	tick(w, sort_cost(len(keys))) or_return
	slice.sort_by(keys, distinct_less)
	for key, i in keys {
		first := i == 0
		if !first {
			previous := keys[i-1]
			first = previous.is_string != key.is_string || previous.number != key.number || previous.text != key.text
		}
		keep[key.index] = first
	}
	return .None
}

@(private)
map_row :: proc(w: ^Work, fields: []Source, item: ^Value) -> (result: ^Value, r: Reason) {
	members, err := make([]Member, len(fields), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for field, i in fields {
		tick(w) or_return
		value := field.literal
		if value == nil {
			found, ok := lookup(w, item, field.path, true) or_return
			if ok {
				value = found
			} else if field.fallback != nil {
				value = field.fallback
			} else {
				value = mk_null(w) or_return
			}
		}
		members[i] = {field.name, value}
	}
	return mk_object(w, members)
}

// The array steps: filter, map, unique and take.
@(private)
run_rows :: proc(w: ^Work, step: Transform_Step, input: ^Value) -> (result: ^Value, r: Reason) {
	if input.kind != .Array || len(input.items) > MAX_ROWS {return nil, .Shape}
	out, err := make([]^Value, len(input.items), w.a)
	keep, kerr := make([]bool, len(input.items) if step.kind == .Unique else 0, w.a)
	if err != nil || kerr != nil {return nil, .Out_Of_Memory}
	if step.kind == .Unique {first_rows(w, input.items, step.path, keep) or_return}
	n := 0
	size := 2
	for item, i in input.items {
		tick(w) or_return
		value := item
		#partial switch step.kind {
		case .Filter:
			found, ok := lookup(w, item, step.path, true) or_return
			if !ok {continue}
			same := json_equal(w, found, step.equals, true) or_return
			if !same {continue}
		case .Unique:
			if !keep[i] {continue}
		case .Take:
			if n >= step.count {continue}
		case .Map:
			value = map_row(w, step.fields, item) or_return
		}
		size = sat_add(size, value.size + (1 if n != 0 else 0))
		if size > w.limits.transform_bytes {return nil, .Limit}
		out[n] = value
		n += 1
	}
	return mk_array(w, out[:n])
}

@(private)
run_step :: proc(w: ^Work, step: Transform_Step, current: ^Value) -> (result: ^Value, r: Reason) {
	if stopped(w) {return nil, .Cancelled}
	switch step.kind {
	case .Pick:
		found, ok := lookup(w, current, step.path, true) or_return
		if !ok {return nil, .Missing}
		result = found
	case .Project:
		budget := MAX_PROJECT_WORK
		result = run_projection(w, step.project, current, &budget) or_return
	case .Filter, .Map, .Unique, .Take:
		result = run_rows(w, step, current) or_return
	}
	if result.size > w.limits.transform_bytes || result.height > MAX_VALUE_DEPTH {return nil, .Limit}
	return result, .None
}

// noko/json-transform.
@(private)
op_transform :: proc(w: ^Work, config: ^Value) -> (result: ^Value, r: Reason) {
	input, has_input := member(config, "input")
	steps, has_steps := member(config, "steps")
	if !has_input || !has_steps {return nil, .Config}
	if input.size > w.limits.transform_bytes || input.height > MAX_VALUE_DEPTH {return nil, .Limit}
	check_keys(w, input) or_return
	check_keys(w, steps) or_return
	program := compile_steps(w, steps) or_return
	current := input
	for step in program {current = run_step(w, step, current) or_return}
	if current.size > w.limits.value_bytes-len(`{"value":}`) || current.height > MAX_VALUE_DEPTH {
		return nil, .Limit
	}
	return object_of(w, {{"value", current}})
}
