package datastep

@(private)
Progress_Mode :: enum {Unknown, Identity_Sweep, Decreasing_Counters, Round_Robin}
@(private, rodata)
PROGRESS_MODES := [Progress_Mode]string {.Unknown = "", .Identity_Sweep = "identity-sweep", .Decreasing_Counters = "decreasing-counters", .Round_Robin = "round-robin"}

@(private)
Progress :: struct {
	mode: Progress_Mode,
	maximum, count: int,
	config, prior, event, baseline: ^Value,
	maximum_known, count_known: bool,
}

@(private)
progress_optional_id :: proc(v: ^Value, partial: bool) -> (string, Reason) {
	if control_null(v) || control_open(v, partial) {return "", .None}
	return control_string(v, 1, 256)
}

@(private)
progress_ids :: proc(w: ^Work, v: ^Value, max_count: int, partial: bool) -> (ids: []^Value, r: Reason) {
	if control_open(v, partial) {return nil, .None}
	items := control_array(v, 0, max_count) or_return
	for item, i in items {
		if control_open(item, partial) {continue}
		name := control_string(item, 1, 256) or_return
		for prev in items[:i] {
			if control_open(prev, partial) {continue}
			tick_bytes(w, min(len(name), len(prev.text))) or_return
			if prev.text == name {return nil, .Identity}
		}
	}
	return items, .None
}

@(private)
progress_enum :: proc(v: ^Value, partial: bool) -> (Progress_Mode, Reason) {
	if control_open(v, partial) {return .Unknown, .None}
	if v == nil || v.kind != .String {return .Unknown, .Config}
	for mode in Progress_Mode {
		if mode != .Unknown && v.text == PROGRESS_MODES[mode] {return mode, .None}
	}
	return .Unknown, .Config
}

@(private)
progress_read :: proc(config: ^Value, partial: bool) -> (p: Progress, r: Reason) {
	if config.size > 1_000_000 {return {}, .Limit}
	p.config = config
	p.mode = progress_enum(control_get(config, "mode"), partial) or_return
	maximum := control_get(config, "maximumTurns")
	p.maximum_known = !control_open(maximum, partial)
	p.maximum = control_uint(maximum, 1, 64, 64, partial) or_return
	p.prior, p.event, p.baseline = control_get(config, "state"), control_get(config, "event"), control_get(config, "baseline")
	if control_null(p.prior) {p.prior = nil}
	if control_null(p.event) {p.event = nil}
	for val in ([]^Value{p.prior, p.event}) {
		if val != nil && !control_open(val, partial) && val.kind != .Object {return {}, .Shape}
	}
	items, budget := control_get(config, "items"), control_get(config, "budgetAvailable")
	if p.mode != .Round_Robin && p.mode != .Unknown && (items != nil || budget != nil) {return {}, .Config}
	if p.mode == .Round_Robin && p.event != nil && !control_open(p.event, partial) {return {}, .Config}
	if p.baseline != nil && (p.mode == .Identity_Sweep || p.mode == .Round_Robin ||
	   (p.prior != nil && !control_open(p.prior, partial))) {return {}, .Config}
	p.count_known = !control_open(p.prior, partial)
	if p.prior != nil && p.count_known {
		version, declared, count := control_get(p.prior, "version"), control_get(p.prior, "maximumTurns"), control_get(p.prior, "count")
		if version == nil || declared == nil || count == nil {return {}, .Config}
		control_uint(version, 1, 1, 1, partial) or_return
		limit := control_uint(declared, 1, 64, p.maximum, partial) or_return
		if !control_open(declared, partial) {
			if p.maximum_known && limit != p.maximum {return {}, .Identity}
			p.maximum, p.maximum_known = limit, true
		}
		prior_mode := progress_enum(control_get(p.prior, "mode"), partial) or_return
		if prior_mode != .Unknown && p.mode != .Unknown && prior_mode != p.mode {return {}, .Identity}
		p.count_known = !control_open(count, partial)
		p.count = control_uint(count, 0, min(limit, p.maximum), 0, partial) or_return
	}
	return p, .None
}

@(private)
progress_output :: proc(w: ^Work, p: Progress, state, payload: []Member) -> (out: ^Value, r: Reason) {
	count := mk_int(w, p.count) or_return
	base := [4]Member {
		{"version", mk_int(w, 1) or_return},
		{"mode", mk_string(w, PROGRESS_MODES[p.mode]) or_return},
		{"maximumTurns", mk_int(w, p.maximum) or_return},
		{"count", count},
	}
	fields: [10]Member
	copy(fields[:], base[:])
	copy(fields[4:], state)
	s := object_of(w, fields[:4+len(state)]) or_return
	fields[0], fields[1] = {"state", s}, {"count", count}
	copy(fields[2:], payload)
	v := object_of(w, fields[:2+len(payload)]) or_return
	if v.size > 1_000_000 {return nil, .Limit}
	return control_envelope(w, v)
}

@(private)
progress_counters :: proc(w: ^Work, v: ^Value, partial: bool) -> (rows: []Member, r: Reason) {
	if v == nil || control_open(v, partial) {return nil, .None}
	if v.kind != .Object {return nil, .Shape}
	if len(v.members) > 16 {return nil, .Limit}
	for m in v.members {
		tick_bytes(w, len(m.key)) or_return
		if len(m.key) == 0 || len(m.key) > 128 {return nil, .Config}
		for i in 0..<len(m.key) {
			switch m.key[i] {
			case 'a'..='z', 'A'..='Z', '0'..='9', '_', '.', '-':
			case: return nil, .Config
			}
		}
		control_uint(m.value, 0, 100_000, 0, partial) or_return
	}
	return v.members, .None
}

@(private)
progress_counter :: proc(w: ^Work, p: Progress, partial: bool) -> (out: ^Value, r: Reason) {
	p := p
	mins, current: []Member
	observed, eligible, pending, accepted, verified: bool
	if p.prior != nil && !control_open(p.prior, partial) {
		control_keys(p.prior, {"version","mode","maximumTurns","count","observed","eligible","minimums"}, nil, partial) or_return
		observed = control_bool(control_get(p.prior, "observed"), false, partial) or_return
		eligible = control_bool(control_get(p.prior, "eligible"), false, partial) or_return
		mins = progress_counters(w, control_get(p.prior, "minimums"), partial) or_return
	} else {
		mins = progress_counters(w, p.baseline, partial) or_return
	}
	if p.event != nil && !control_open(p.event, partial) {
		control_keys(p.event, nil, {"counts","pending","accepted","verified"}, partial) or_return
		current = progress_counters(w, control_get(p.event, "counts"), partial) or_return
		pending = control_bool(control_get(p.event, "pending"), false, partial) or_return
		accepted = control_bool(control_get(p.event, "accepted"), false, partial) or_return
		verified = control_bool(control_get(p.event, "verified"), false, partial) or_return
	}
	active := p.event != nil && p.count < p.maximum
	if partial {
		if active && p.count_known && p.maximum_known {
			union_count := len(mins)
			for observation in current {
				tick_bytes(w, len(observation.key)) or_return
				if _, common := find_member(mins, observation.key); !common {union_count += 1}
			}
			if union_count > 16 {return nil, .Limit}
		}
		return nil, .None
	}
	merged: [16]Member
	n := 0
	if active {
		left, right := 0, 0
		comparable, decreased, positive := false, false, false
		for left < len(mins) || right < len(current) {
			tick(w, 3) or_return
			if n == len(merged) {return nil, .Limit}

			switch {
			case right == len(current) || left < len(mins) && mins[left].key < current[right].key:
				merged[n] = mins[left]
				left += 1
			case left == len(mins) || current[right].key < mins[left].key:
				now := control_uint(current[right].value, 0, 100_000, 0, false) or_return
				positive |= now > 0
				merged[n] = current[right]
				right += 1
			case:
				old := control_uint(mins[left].value, 0, 100_000, 0, false) or_return
				now := control_uint(current[right].value, 0, 100_000, 0, false) or_return
				positive |= now > 0
				comparable = true
				decreased |= now < old
				merged[n] = current[right] if now < old else mins[left]
				left += 1
				right += 1
			}
			n += 1
		}
		eligible = accepted && (pending || positive) && (decreased || !observed && !comparable && verified)
		observed = true
		p.count += 1
		mins = merged[:n]
	} else if p.event != nil {
		eligible = false
	}
	return progress_output(w, p, {
		{"minimums", object_of(w, mins) or_return},
		{"observed", mk_bool(w, observed) or_return},
		{"eligible", mk_bool(w, eligible) or_return},
	}, {{"canContinue", mk_bool(w, eligible && p.count < p.maximum) or_return}})
}

@(private)
progress_infer :: proc(p: Progress) -> (mode: Progress_Mode, r: Reason) {
	possible: bit_set[Progress_Mode] = {.Identity_Sweep, .Decreasing_Counters, .Round_Robin}
	if control_get(p.config, "items") != nil || control_get(p.config, "budgetAvailable") != nil {
		possible &= {.Round_Robin}
	}
	if p.baseline != nil {possible &= {.Decreasing_Counters}}
	if p.prior != nil && !control_open(p.prior, true) {
		stored := progress_enum(control_get(p.prior, "mode"), true) or_return
		if stored != .Unknown {possible &= {stored}}
		if control_get(p.prior, "seen") == nil && control_get(p.prior, "minimums") == nil &&
		   control_get(p.prior, "ids") == nil {return .Unknown, .Config}
		for m in p.prior.members {
			switch m.key {
			case "mode", "version", "maximumTurns", "count":
			case "eligible": possible &= {.Identity_Sweep, .Decreasing_Counters}
			case "done", "known", "excluded", "seen": possible &= {.Identity_Sweep}
			case "observed", "minimums": possible &= {.Decreasing_Counters}
			case "ids", "cursor": possible &= {.Round_Robin}
			case: return .Unknown, .Config
			}
		}
	}
	if p.event != nil && !control_open(p.event, true) {
		possible -= {.Round_Robin}
		for m in p.event.members {
			switch m.key {
			case "accepted":
			case "counts", "pending", "verified": possible &= {.Decreasing_Counters}
			case "identity", "token", "advanced", "idle", "published", "boundary", "proofs":
				possible &= {.Identity_Sweep}
			case: return .Unknown, .Config
			}
		}
	}
	if possible == {} {return .Unknown, .Config}
	for candidate in Progress_Mode {
		if possible == {candidate} {return candidate, .None}
	}
	return .Unknown, .None
}

@(private)
progress_dispatch :: proc(w: ^Work, p: Progress, partial: bool) -> (out: ^Value, r: Reason) {
	p := p
	if partial && p.mode == .Unknown {p.mode = progress_infer(p) or_return}
	switch p.mode {
	case .Identity_Sweep: return progress_identity(w, p, partial)
	case .Decreasing_Counters: return progress_counter(w, p, partial)
	case .Round_Robin: return progress_round_robin(w, p, partial)
	case .Unknown:
		if !partial {return nil, .Config}
		// Only the event fields common to both observation modes can remain.
		control_bool(control_get(p.event, "accepted"), false, true) or_return
	}
	return nil, .None
}

@(private)
check_progress_tracker :: proc(w: ^Work, config: ^Value) -> (r: Reason) {
	p := progress_read(config, true) or_return
	progress_dispatch(w, p, true) or_return
	return .None
}

@(private)
op_progress_tracker :: proc(w: ^Work, config: ^Value) -> (out: ^Value, r: Reason) {
	p := progress_read(config, false) or_return
	return progress_dispatch(w, p, false)
}
