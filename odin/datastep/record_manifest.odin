package datastep


@(private)
Manifest_Action :: enum {Unknown, Partition, Admit, Merge, Recover}

@(private)
Manifest_Field :: enum {
	Entries, Available_Keys, Oversized_Keys, Acknowledged, Selected_Keys, Unavailable_Acknowledged_Keys,
	Current, Retain_Keys, Available, Priority, Examined_Keys, Maximum_Items, Maximum_Bytes,
	Requested_Keys, Returned_Keys, Pending_Keys, Attempted_Keys, Deferred_Keys, Context, Expected_Context,
}

@(private, rodata)
MANIFEST_KEYS := [Manifest_Field]string {
	.Entries = "entries", .Available_Keys = "availableKeys", .Oversized_Keys = "oversizedKeys",
	.Acknowledged = "acknowledged", .Selected_Keys = "selectedKeys",
	.Unavailable_Acknowledged_Keys = "unavailableAcknowledgedKeys", .Current = "current",
	.Retain_Keys = "retainKeys", .Available = "available", .Priority = "priority",
	.Examined_Keys = "examinedKeys", .Maximum_Items = "maximumItems", .Maximum_Bytes = "maximumBytes",
	.Requested_Keys = "requestedKeys", .Returned_Keys = "returnedKeys", .Pending_Keys = "pendingKeys",
	.Attempted_Keys = "attemptedKeys", .Deferred_Keys = "deferredKeys",
	.Context = "context", .Expected_Context = "expectedContext",
}

@(private)
Manifest_Row :: struct {
	key, version: string,
	row, key_value, body: ^Value,
	index: int,
}

@(private)
Manifest_List :: struct {
	rows, sorted: []Manifest_Row,
	unknown: bool,
}

@(private)
Manifest :: struct {
	action: Manifest_Action,
	lists: [Manifest_Field]Manifest_List,
	fields: [Manifest_Field]^Value,
	max_items, max_bytes: int,
	postprocess: []Transform_Step,
	postprocess_requested: bool,
}

@(private)
manifest_text :: proc(w: ^Work, v: ^Value) -> (s: string, r: Reason) {
	s = control_string(v, 1, 1024) or_return
	tick_bytes(w, len(s)) or_return
	for i in 0..<len(s) {
		if s[i] < 32 {return "", .Config}
	}
	return s, .None
}

@(private)
manifest_list :: proc(w: ^Work, v: ^Value, field: Manifest_Field, partial: bool) -> (out: Manifest_List, r: Reason) {
	if v == nil {return {}, .None}
	if control_open(v, partial) {return {unknown = true}, .None}
	items := control_array(v, 0, MAX_ROWS) or_return
	rows, err := make([]Manifest_Row, len(items), w.a)
	if err != nil {return {}, .Out_Of_Memory}
	sorted, sort_err := make([]Manifest_Row, len(items), w.a)
	if sort_err != nil {return {}, .Out_Of_Memory}
	n := 0
	max_key := 0
	unknown := false
	for item, i in items {
		tick(w) or_return
		if control_open(item, partial) {unknown = true; continue}
		row := Manifest_Row{row = item, key_value = item, index = i}
		#partial switch field {
		case .Entries, .Current, .Priority, .Acknowledged, .Available:
			extra := "payload" if field == .Available else "value"
			required := []string{"key", "version", extra}
			if field == .Acknowledged {required = required[:2]}
			control_keys(item, required, nil, partial) or_return
			row.key_value = control_get(item, "key")
			version := control_get(item, "version")
			if !control_open(version, partial) {row.version = manifest_text(w, version) or_return}
			row.body = control_get(item, extra)
		}
		if control_open(row.key_value, partial) {unknown = true; continue}
		row.key = manifest_text(w, row.key_value) or_return
		max_key = max(max_key, len(row.key))
		rows[n], sorted[n] = row, row
		n += 1
	}
	// Bounded merge sort charges each comparison and keeps the source order separate.
	scratch, scratch_err := make([]Manifest_Row, n, w.a)
	if scratch_err != nil {return {}, .Out_Of_Memory}
	sorted = sorted[:n]
	for width := 1; width < n; width *= 2 {
		for start := 0; start < n; start += 2*width {
			left, right := start, min(n, start+width)
			mid, end := right, min(n, start+2*width)
			for i in start..<end {
				tick_bytes(w, max_key) or_return
				if left < mid && (right == end || sorted[left].key <= sorted[right].key) {
					scratch[i] = sorted[left]
					left += 1
				} else {
					scratch[i] = sorted[right]
					right += 1
				}
			}
		}
		sorted, scratch = scratch, sorted
	}
	for i in 1..<n {
		tick_bytes(w, max_key) or_return
		if sorted[i-1].key == sorted[i].key {return {}, .Identity}
	}
	return {rows[:n], sorted, unknown}, .None
}

@(private)
manifest_find :: proc(w: ^Work, list: Manifest_List, key: string) -> (row: ^Manifest_Row, r: Reason) {
	lo, hi := 0, len(list.sorted)
	for lo < hi {
		i := lo + (hi-lo)/2
		candidate := &list.sorted[i]
		tick_bytes(w, min(len(key), len(candidate.key))) or_return
		if candidate.key == key {return candidate, .None}
		if candidate.key < key {lo = i+1} else {hi = i}
	}
	return nil, .None
}

@(private)
manifest_ack :: proc(w: ^Work, list: Manifest_List, row: Manifest_Row) -> (ok: bool, r: Reason) {
	ack := manifest_find(w, list, row.key) or_return
	if ack == nil {return false, .None}
	tick_bytes(w, min(len(row.version), len(ack.version))) or_return
	return row.version == ack.version, .None
}

@(private)
manifest_subset :: proc(w: ^Work, list, of: Manifest_List) -> (r: Reason) {
	for row in list.rows {
		found := manifest_find(w, of, row.key) or_return
		if found == nil && !of.unknown {return .Identity}
	}
	return .None
}

@(private)
manifest_disjoint :: proc(w: ^Work, a, b: Manifest_List) -> (r: Reason) {
	for row in a.rows {
		found := manifest_find(w, b, row.key) or_return
		if found != nil {return .Identity}
	}
	return .None
}

@(private)
manifest_union :: proc(w: ^Work, a, b, all: Manifest_List) -> (r: Reason) {
	manifest_disjoint(w, a, b) or_return
	manifest_subset(w, a, all) or_return
	manifest_subset(w, b, all) or_return
	if !a.unknown && !b.unknown && !all.unknown && len(a.rows)+len(b.rows) != len(all.rows) {return .Identity}
	return .None
}

@(private)
manifest_output :: proc(w: ^Work, rows: []Manifest_Row, keys: bool) -> (v: ^Value, r: Reason) {
	values, err := make([]^Value, len(rows), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	for row, i in rows {
		tick(w) or_return
		values[i] = row.key_value if keys else row.row
	}
	return mk_array(w, values)
}

@(private)
manifest_profile :: proc "contextless" (action: Manifest_Action) -> (required, optional: bit_set[Manifest_Field]) {
	required = {.Entries}
	switch action {
	case .Unknown:
	case .Partition:
		required += {.Available_Keys}
		optional = {.Oversized_Keys, .Acknowledged, .Selected_Keys, .Unavailable_Acknowledged_Keys}
	case .Admit:
		required += {.Available}
		optional = {.Acknowledged, .Priority, .Examined_Keys, .Maximum_Items, .Maximum_Bytes}
	case .Merge: required += {.Current, .Retain_Keys}
	case .Recover:
		required += {.Requested_Keys, .Returned_Keys, .Pending_Keys, .Available_Keys, .Context, .Expected_Context}
		optional = {.Unavailable_Acknowledged_Keys, .Acknowledged, .Attempted_Keys, .Deferred_Keys}
	}
	return
}

@(private)
manifest_decode :: proc(w: ^Work, config: ^Value, partial: bool, m: ^Manifest) -> (r: Reason) {
	action := control_get(config, "action")
	if !control_open(action, partial) {
		name := control_string(action, 1, 9) or_return
		switch name {
		case "partition": m.action = .Partition
		case "admit": m.action = .Admit
		case "merge": m.action = .Merge
		case "recover": m.action = .Recover
		case: return .Config
		}
	}
	if steps := control_get(config, "postprocess"); steps != nil {
		m.postprocess_requested = true
		if !control_open(steps, partial) {
			check_keys(w, steps) or_return
			if partial && has_template(steps) {
				check_manifest_steps(w, steps) or_return
			} else {
				m.postprocess = compile_steps(w, steps) or_return
			}
		}
	}
	v := control_get(config, "value")
	if control_open(v, partial) {return .None}
	if v == nil || v.kind != .Object {return .Shape}
	stated: bit_set[Manifest_Field]
	for entry in v.members {
		known := false
		for f in Manifest_Field {
			if entry.key != MANIFEST_KEYS[f] {continue}
			stated += {f}
			m.fields[f] = entry.value
			known = true
			break
		}
		if !known {return .Config}
	}
	selected := m.action
	possible := 0
	for action in Manifest_Action {
		if action == .Unknown || selected != .Unknown && action != selected {continue}
		required, optional := manifest_profile(action)
		if required <= stated && stated <= required|optional {
			m.action = action
			possible += 1
		}
	}
	if possible == 0 {return .Config}
	if possible > 1 {m.action = .Unknown}
	for f in Manifest_Field {
		item := m.fields[f]
		#partial switch f {
		case .Context, .Expected_Context, .Maximum_Items, .Maximum_Bytes:
		case: m.lists[f] = manifest_list(w, item, f, partial) or_return
		}
	}
	m.max_items = control_uint(m.fields[.Maximum_Items], 1, MAX_ROWS, 40, partial) or_return
	m.max_bytes = control_uint(m.fields[.Maximum_Bytes], 2, MAX_VALUE_BYTES, 1_000_000, partial) or_return
	return manifest_relations(w, m, partial)
}

@(private)
manifest_relations :: proc(w: ^Work, m: ^Manifest, partial: bool) -> (r: Reason) {
	all := m.lists[.Entries]
	available := m.lists[.Available_Keys]
	oversized := m.lists[.Oversized_Keys]
	unavailable := m.lists[.Unavailable_Acknowledged_Keys]
	ack := m.lists[.Acknowledged]
	switch m.action {
	case .Unknown:
	case .Partition:
		if m.fields[.Selected_Keys] == nil {m.lists[.Selected_Keys] = all}
		selected := m.lists[.Selected_Keys]
		manifest_subset(w, selected, all) or_return
		manifest_subset(w, available, selected) or_return
		manifest_subset(w, oversized, selected) or_return
		manifest_disjoint(w, available, oversized) or_return
		manifest_subset(w, unavailable, all) or_return
	case .Merge:
		manifest_subset(w, m.lists[.Retain_Keys], all) or_return
		current := m.lists[.Current]
		count := len(current.rows)
		for row in m.lists[.Retain_Keys].rows {
			found := manifest_find(w, current, row.key) or_return
			if found == nil && !current.unknown {count += 1}
		}
		if count > MAX_ROWS {return .Limit}
	case .Admit:
		if m.fields[.Examined_Keys] == nil {m.lists[.Examined_Keys] = all}
		manifest_subset(w, m.lists[.Examined_Keys], all) or_return
		for body in m.lists[.Available].rows {
			entry := manifest_find(w, all, body.key) or_return
			if entry == nil {
				if !all.unknown {return .Identity}
			} else if entry.version != "" && body.version != "" {
				tick_bytes(w, min(len(entry.version), len(body.version))) or_return
				if entry.version != body.version {return .Identity}
			}
		}
	case .Recover:
		c, e := m.fields[.Context], m.fields[.Expected_Context]
		equal: bool
		if partial {equal = manifest_context_matches(w, c, e) or_return} else {equal = json_equal(w, c, e, false) or_return}
		if !equal {return .Identity}
		requested, returned, pending := m.lists[.Requested_Keys], m.lists[.Returned_Keys], m.lists[.Pending_Keys]
		manifest_subset(w, requested, all) or_return
		manifest_union(w, returned, pending, requested) or_return
		manifest_subset(w, returned, available) or_return
		manifest_subset(w, available, all) or_return
		manifest_subset(w, pending, all) or_return
		manifest_subset(w, unavailable, all) or_return
		manifest_disjoint(w, available, pending) or_return
		manifest_disjoint(w, available, unavailable) or_return
		manifest_disjoint(w, pending, unavailable) or_return
		if !available.unknown && !pending.unknown && !unavailable.unknown && !all.unknown &&
		   len(available.rows)+len(pending.rows)+len(unavailable.rows) != len(all.rows) {return .Identity}
		for key in unavailable.rows {
			row := manifest_find(w, all, key.key) or_return
			if row == nil || row.version == "" {continue}
			proof := manifest_find(w, ack, row.key) or_return
			if proof == nil {
				if !ack.unknown {return .Identity}
			} else if proof.version != "" {
				tick_bytes(w, min(len(proof.version), len(row.version))) or_return
				if proof.version != row.version {return .Identity}
			}
		}
		has_attempted := m.fields[.Attempted_Keys] != nil
		has_deferred := m.fields[.Deferred_Keys] != nil
		if has_attempted != has_deferred {return .Identity}
		if has_attempted {
			attempted, deferred := m.lists[.Attempted_Keys], m.lists[.Deferred_Keys]
			manifest_union(w, attempted, deferred, requested) or_return
			manifest_subset(w, returned, attempted) or_return
			manifest_subset(w, deferred, pending) or_return
		}
	}
	return .None
}

// A substitution can replace an entire subtree. Concrete siblings still have
// to describe the same context.
@(private)
manifest_context_matches :: proc(w: ^Work, left, right: ^Value) -> (ok: bool, r: Reason) {
	tick(w) or_return
	if control_open(left, true) || control_open(right, true) {return true, .None}
	if left.kind != right.kind {return false, .None}
	#partial switch left.kind {
	case .Array:
		if len(left.items) != len(right.items) {return false, .None}
		for item, i in left.items {
			matches := manifest_context_matches(w, item, right.items[i]) or_return
			if !matches {return false, .None}
		}
	case .Object:
		if len(left.members) != len(right.members) {return false, .None}
		for item, i in left.members {
			tick_bytes(w, len(item.key)) or_return
			if item.key != right.members[i].key {return false, .None}
			matches := manifest_context_matches(w, item.value, right.members[i].value) or_return
			if !matches {return false, .None}
		}
	case: return json_equal(w, left, right, false)
	}
	return true, .None
}

@(private)
check_record_manifest :: proc(w: ^Work, config: ^Value) -> Reason {
	m: Manifest
	return manifest_decode(w, config, true, &m)
}

@(private)
manifest_partition :: proc(w: ^Work, m: ^Manifest) -> (out: ^Value, r: Reason) {
	rows := m.lists[.Entries].rows
	bins, err := make([]Manifest_Row, len(rows)*4, w.a)
	if err != nil {return nil, .Out_Of_Memory}
	counts: [4]int
	for row in rows {
		available := manifest_find(w, m.lists[.Available_Keys], row.key) or_return
		oversized := manifest_find(w, m.lists[.Oversized_Keys], row.key) or_return
		selected := manifest_find(w, m.lists[.Selected_Keys], row.key) or_return
		unavailable := manifest_find(w, m.lists[.Unavailable_Acknowledged_Keys], row.key) or_return
		ack := manifest_ack(w, m.lists[.Acknowledged], row) or_return
		bin := -1
		switch {
		case available != nil: bin = 0
		case oversized != nil: bin = 1
		case selected != nil: bin = 3 if ack else 2
		case unavailable != nil && ack: bin = 3
		}
		if bin >= 0 {
			bins[bin*len(rows)+counts[bin]] = row
			counts[bin] += 1
		}
	}
	members: [5]Member
	for key, i in ([]string{"available", "oversized", "pending", "acknowledgedMissing"}) {
		members[i] = {key, manifest_output(w, bins[i*len(rows):i*len(rows)+counts[i]], false) or_return}
	}
	members[4] = {"needsRecovery", mk_bool(w, counts[2] != 0) or_return}
	return object_of(w, members[:])
}

@(private)
manifest_merge :: proc(w: ^Work, m: ^Manifest) -> (out: ^Value, r: Reason) {
	current, old := m.lists[.Current], m.lists[.Entries]
	rows, err := make([]Manifest_Row, len(current.rows)+len(old.rows), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	n := copy(rows, current.rows)
	for row in old.rows {
		have := manifest_find(w, current, row.key) or_return
		retain := manifest_find(w, m.lists[.Retain_Keys], row.key) or_return
		if have == nil && retain != nil {
			rows[n] = row
			n += 1
		}
	}
	entries := manifest_output(w, rows[:n], false) or_return
	retained := manifest_output(w, rows[len(current.rows):n], true) or_return
	return object_of(w, {{"entries", entries}, {"retainedKeys", retained}})
}

@(private)
manifest_recover :: proc(w: ^Work, m: ^Manifest) -> (out: ^Value, r: Reason) {
	pending, unavailable := m.lists[.Pending_Keys], m.lists[.Unavailable_Acknowledged_Keys]
	p, pe := make([]Manifest_Row, len(pending.rows), w.a)
	a, ae := make([]Manifest_Row, len(unavailable.rows), w.a)
	if pe != nil || ae != nil {return nil, .Out_Of_Memory}
	pn, an := 0, 0
	for row in m.lists[.Entries].rows {
		pr := manifest_find(w, pending, row.key) or_return
		ar := manifest_find(w, unavailable, row.key) or_return
		if pr != nil {p[pn] = row; pn += 1}
		if ar != nil {a[an] = row; an += 1}
	}
	return object_of(w, {
		{"retainedPending", manifest_output(w, p[:pn], false) or_return},
		{"retainedAcknowledged", manifest_output(w, a[:an], false) or_return},
		{"coveredKeys", manifest_output(w, m.lists[.Available_Keys].sorted, true) or_return},
		{"pendingKeys", manifest_output(w, pending.sorted, true) or_return},
		{"hasProgress", mk_bool(w, len(m.lists[.Returned_Keys].rows) != 0) or_return},
	})
}

@(private)
op_record_manifest :: proc(w: ^Work, config: ^Value) -> (out: ^Value, r: Reason) {
	m: Manifest
	manifest_decode(w, config, false, &m) or_return
	payload: ^Value
	switch m.action {
	case .Unknown: return nil, .Config
	case .Partition: payload = manifest_partition(w, &m) or_return
	case .Merge: payload = manifest_merge(w, &m) or_return
	case .Recover: payload = manifest_recover(w, &m) or_return
	case .Admit: payload = manifest_admit(w, &m) or_return
	}
	if !m.postprocess_requested {return control_envelope(w, payload)}
	return manifest_postprocess(w, payload, m.postprocess)
}
