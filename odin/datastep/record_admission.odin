package datastep

@(private)
manifest_admit :: proc(w: ^Work, m: ^Manifest) -> (out: ^Value, r: Reason) {
	all, ack := m.lists[.Entries], m.lists[.Acknowledged]
	bodies, examined, priority := m.lists[.Available], m.lists[.Examined_Keys], m.lists[.Priority]
	n := len(all.rows)
	preferred, pe := make([]bool, n, w.a)
	handled, he := make([]bool, n, w.a)
	admitted, ae := make([]bool, n, w.a)
	order, oe := make([]Manifest_Row, n, w.a)
	bins, be := make([]^Value, 6*n, w.a)
	if pe != nil || he != nil || ae != nil || oe != nil || be != nil {return nil, .Out_Of_Memory}
	counts: [6]int
	for row in all.rows {
		matched := manifest_ack(w, ack, row) or_return
		if matched {
			handled[row.index] = true
			bins[3*n+counts[3]] = row.row
			counts[3] += 1
		}
	}
	reusable := true
	for row in priority.rows {
		entry := manifest_find(w, all, row.key) or_return
		if entry == nil || handled[entry.index] {reusable = false; break}
		equal := json_equal(w, entry.row, row.row, false) or_return
		if !equal {reusable = false; break}
	}
	ordered := 0
	if reusable {
		for row in priority.rows {
			entry := manifest_find(w, all, row.key) or_return
			preferred[entry.index] = true
			order[ordered] = entry^
			ordered += 1
		}
	}
	for row in all.rows {
		tick(w) or_return
		if !preferred[row.index] && !handled[row.index] {
			order[ordered] = row
			ordered += 1
		}
	}
	bytes := 2
	for row in order[:ordered] {
		body := manifest_find(w, bodies, row.key) or_return
		if body == nil {
			seen := manifest_find(w, examined, row.key) or_return
			if seen != nil {
				bins[4*n+counts[4]] = row.key_value
				counts[4] += 1
			}
			continue
		}
		size := body.body.size
		if size > m.max_bytes-2 {
			bins[5*n+counts[5]] = row.key_value
			counts[5] += 1
			continue
		}
		charge := size + (1 if counts[0] != 0 else 0)
		if counts[0] >= m.max_items || charge > m.max_bytes-bytes {continue}
		bins[counts[0]] = row.row
		bins[n+counts[0]] = body.body
		counts[0] += 1
		admitted[row.index] = true
		bytes += charge
	}
	for row in all.rows {
		tick(w) or_return
		if !handled[row.index] && !admitted[row.index] {
			bins[2*n+counts[2]] = row.row
			counts[2] += 1
		}
	}
	counts[1] = counts[0]
	keys := []string{"admitted", "records", "deferred", "handled", "unavailableKeys", "oversizedKeys"}
	members: [6]Member
	for key, i in keys {
		members[i] = {key, mk_array(w, bins[i*n:i*n+counts[i]]) or_return}
	}
	return object_of(w, members[:])
}

@(private)
check_manifest_steps :: proc(w: ^Work, steps: ^Value) -> (r: Reason) {
	items := control_array(steps, 0, MAX_TRANSFORM_STEPS) or_return
	for item in items {
		if control_open(item, true) {continue}
		if item.kind != .Object || len(item.members) != 1 {return .Config}
		op := item.members[0]
		switch op.key {
		case "pick", "unique", "project", "map", "filter", "take":
		case: return .Config
		}
		if !has_template(op.value) {
			compile_step(w, item) or_return
			continue
		}
		if control_open(op.value, true) {continue}
		switch op.key {
		case "filter":
			control_keys(op.value, {"path", "equals"}, nil, true) or_return
			path := control_get(op.value, "path")
			if !control_open(path, true) {pointer_value(w, path) or_return}
		case "map":
			if op.value.kind != .Object || len(op.value.members) > MAX_FIELDS {return .Config}
			for field in op.value.members {
				src := field.value
				if control_open(src, true) {continue}
				if src.kind == .Object && len(src.members) == 1 && control_get(src, "literal") != nil {continue}
				if src.kind == .Object {
					control_keys(src, {"path"}, {"default"}, true) or_return
					path := control_get(src, "path")
					if control_open(path, true) {continue}
				}
				compile_source(w, field.key, src) or_return
			}
		case "project":
			check_manifest_projection(w, op.value, 0) or_return
		case: compile_step(w, item) or_return
		}
	}
	return .None
}

@(private)
manifest_postprocess :: proc(w: ^Work, payload: ^Value, program: []Transform_Step) -> (out: ^Value, r: Reason) {
	current := payload
	passed := true
	for step in program {
		next, why := run_step(w, step, current)
		#partial switch why {
		case .None: current = next
		case .Missing, .Shape, .Identity, .Input, .Limit:
			if w.exhausted {return nil, why}
			passed = false
		case: return nil, why
		}
		if !passed {break}
	}
	status := mk_string(w, "ok" if passed else "failed") or_return
	extra: [2]Member
	if passed {
		extra[0] = {"processed", current}
		extra[1] = {"postprocess", object_of(w, {{"status", status}}) or_return}
	} else {
		report := object_of(w, {
			{"status", status},
			{"reason", mk_string(w, "input-shape-or-limit") or_return},
			{"retryProvider", mk_bool(w, false) or_return},
		}) or_return
		extra[0] = {"postprocess", report}
	}
	n := 2 if passed else 1
	members, err := make([]Member, len(payload.members)+n, w.a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(members, payload.members)
	copy(members[len(payload.members):], extra[:n])
	result := object_of(w, members) or_return
	return control_envelope(w, result, {
		{"postprocessPassed", mk_bool(w, passed) or_return},
		{"postprocessFailed", mk_bool(w, !passed) or_return},
	})
}

@(private)
check_manifest_projection :: proc(w: ^Work, fields: ^Value, depth: int) -> (r: Reason) {
	if control_open(fields, true) {return .None}
	if fields.kind != .Object || len(fields.members) > MAX_FIELDS || depth > MAX_PROJECT_DEPTH {return .Config}
	for m in fields.members {
		tick(w) or_return
		v := m.value
		if control_open(v, true) {continue}
		if v.kind == .String {pointer_value(w, v) or_return; continue}
		if v.kind != .Object {return .Config}
		if nonempty := control_get(v, "nonEmpty"); nonempty != nil {
			if len(v.members) != 1 {return .Config}
			if !control_open(nonempty, true) {pointer_value(w, nonempty) or_return}
			continue
		}
		from := control_get(v, "from")
		if from == nil || len(v.members) != 2 {return .Config}
		if !control_open(from, true) {pointer_value(w, from) or_return}
		nested := control_get(v, "fields")
		if nested == nil {nested = control_get(v, "mapValues")}
		if nested == nil {return .Config}
		check_manifest_projection(w, nested, depth+1) or_return
	}
	return .None
}
