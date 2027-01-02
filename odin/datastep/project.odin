package datastep

@(private)
MAX_FIELDS :: 256
@(private)
MAX_PROJECT_DEPTH :: 16
@(private)
MAX_PROJECT_WORK :: 100_000

@(private)
Pick_Kind :: enum u8 {Value, Non_Empty, Fields, Map_Values}

@(private)
Selection :: struct {
	name:  string,
	kind:  Pick_Kind,
	path:  Pointer,
	child: []Selection, // Fields and Map_Values
}

// fields is the "project" argument or a nested "fields"/"mapValues" object. Its
// members are in byte order, which is the order of the output.
@(private)
compile_projection :: proc(w: ^Work, fields: ^Value, depth: int) -> (out: []Selection, r: Reason) {
	if fields.kind != .Object || len(fields.members) > MAX_FIELDS || depth > MAX_PROJECT_DEPTH {return nil, .Config}
	list, err := make([]Selection, len(fields.members), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for m, i in fields.members {
		tick(w) or_return
		s := &list[i]
		s.name = m.key
		spec := m.value
		if spec.kind == .String {
			s.path = pointer_value(w, spec) or_return
			continue
		}
		if spec.kind != .Object {return nil, .Config}
		if v, ok := member(spec, "nonEmpty"); ok && len(spec.members) == 1 {
			s.kind = .Non_Empty
			s.path = pointer_value(w, v) or_return
			continue
		}
		from, has_from := member(spec, "from")
		if !has_from || len(spec.members) != 2 {return nil, .Config}
		s.path = pointer_value(w, from) or_return
		if nested, ok := member(spec, "fields"); ok {
			s.kind = .Fields
			s.child = compile_projection(w, nested, depth+1) or_return
		} else if values, has := member(spec, "mapValues"); has {
			s.kind = .Map_Values
			s.child = compile_projection(w, values, depth+1) or_return
		} else {
			return nil, .Config
		}
	}
	return list, .None
}

@(private)
project_tick :: proc(w: ^Work, budget: ^int) -> Reason {
	if budget^ == 0 {return .Limit}
	budget^ -= 1
	return tick(w)
}

// A missing value is left out, null stays null.
@(private)
run_projection :: proc(w: ^Work, plan: []Selection, input: ^Value, budget: ^int) -> (result: ^Value, r: Reason) {
	project_tick(w, budget) or_return
	if input.kind != .Object {return nil, .Shape}
	members, err := make([]Member, len(plan), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	n := 0
	for s in plan {
		project_tick(w, budget) or_return
		found, ok := lookup(w, input, s.path, true) or_return
		if !ok && s.kind != .Non_Empty {continue}
		value: ^Value
		switch {
		case s.kind == .Non_Empty:
			filled := false
			if ok {
				#partial switch found.kind {
				case .Null:
				case .Array: filled = len(found.items) != 0
				case .Object: filled = len(found.members) != 0
				case: return nil, .Shape
				}
			}
			value = mk_bool(w, filled) or_return
		case found.kind == .Null || s.kind == .Value:
			value = found
		case s.kind == .Fields:
			value = run_projection(w, s.child, found, budget) or_return
		case s.kind == .Map_Values:
			value = run_map_values(w, s.child, found, budget) or_return
		}
		members[n] = {s.name, value}
		n += 1
	}
	return mk_object(w, members[:n])
}

@(private)
run_map_values :: proc(w: ^Work, plan: []Selection, input: ^Value, budget: ^int) -> (result: ^Value, r: Reason) {
	if input.kind != .Object || len(input.members) > MAX_ROWS {return nil, .Shape}
	members, err := make([]Member, len(input.members), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	size := 2
	for m, i in input.members {
		value := run_projection(w, plan, m.value, budget) or_return
		members[i] = {m.key, value}
		size = sat_add(size, value.size)
		if size > w.limits.transform_bytes {return nil, .Limit}
	}
	return mk_object(w, members)
}
