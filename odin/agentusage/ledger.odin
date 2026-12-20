package agentusage

// Single-writer ledger. Validation order (design.md § Reduction):
// 1 nil/uninit/serial/filter, Wrong_Run, Invalid_Key, Empty/Wrong_Owner
// 2 sealed/sequence Stale/Duplicate/Conflict/Gap/Limit
// 3 Invalid_Event, Bad_Epoch   4 Invalid_Usage/Range   5 atomic apply (Overflow)
// Every refusal leaves the ledger unchanged; applies go through a candidate.

init :: proc(l: ^Ledger, run: u64) -> Status {
	if l == nil || l.initialized || run == 0 {
		return .Invalid_Argument
	}
	l.run = run
	l.initialized = true
	return .Applied
}

@(private)
ledger_ready :: proc(l: ^Ledger) -> bool {
	return l != nil && l.initialized
}

@(private)
serial_ok :: proc(s: u32) -> bool {
	return s >= 1 && s <= MAX_SLOTS
}

// Stage-1 key checks after the serial bound. Returns .Applied when usable.
@(private)
key_check :: proc(l: ^Ledger, key: Key) -> Status {
	if key.run != l.run {
		return .Wrong_Run
	}
	if !key_dims_valid(key) {
		return .Invalid_Key
	}
	return .Applied
}

reserve :: proc(l: ^Ledger, key: Key) -> Status {
	if !ledger_ready(l) || !serial_ok(key.serial) {
		return .Invalid_Argument
	}
	if st := key_check(l, key); st != .Applied {
		return st
	}
	slot := &l.slots[key.serial - 1]
	switch slot.phase {
	case .Empty:
		slot^ = Slot{phase = .Open, key = key, epoch = 1, sequence = 0}
		return .Applied
	case .Open, .Sealed:
		return .Duplicate if slot.key == key else .Wrong_Owner
	}
	return .Invalid_Argument
}

@(private)
canonical_obs :: proc(ev: Event) -> (Sample, bool) {
	if ev.kind != .Patch && ev.kind != .Replace && ev.kind != .Reset {
		return {}, false
	}
	s, st := canonical_sample(ev.usage)
	if st != .Applied {
		return {}, false
	}
	return s, true
}

@(private)
mode_legal :: proc(d: Disposition, m: Final_Mode) -> bool {
	if (d != .Success && d != .Failed && d != .Cancelled && d != .Timed_Out && d != .Unknown) ||
		(m != .None && m != .Patch && m != .Replace && m != .Discard) {
		return false
	}
	if d == .Success && m == .Discard {
		return false
	}
	if d == .Unknown {
		return m == .Discard
	}
	return true
}

// Canonical terminal sample; ok=false means invalid evidence (never Duplicate).
@(private)
canonical_fin :: proc(rc: Receipt) -> (Sample, bool) {
	if !mode_legal(rc.disposition, rc.mode) {
		return {}, false
	}
	s, st := canonical_sample(rc.usage)
	if rc.mode == .None || rc.mode == .Discard {
		if st != .Applied || !sample_is_empty(s) {
			return {}, false
		}
		return {}, true
	}
	if st != .Applied {
		return {}, false
	}
	return s, true
}

@(private)
last_matches_obs :: proc(slot: ^Slot, ev: Event, s: Sample) -> bool {
	return slot.last.present && !slot.last.is_finish &&
		slot.last.sequence == ev.sequence && slot.last.epoch == ev.epoch &&
		slot.last.kind == ev.kind && sample_equal(slot.last.sample, s)
}

@(private)
last_matches_fin :: proc(slot: ^Slot, rc: Receipt, s: Sample) -> bool {
	return slot.last.present && slot.last.is_finish &&
		slot.last.sequence == rc.sequence && slot.last.epoch == rc.epoch &&
		slot.last.disposition == rc.disposition && slot.last.mode == rc.mode &&
		sample_equal(slot.last.sample, s)
}

@(private)
patch_sample :: proc(cur, delta: Sample) -> Sample {
	out := cur
	if .Input in delta.present { out.present += {.Input}; out.input_tokens = delta.input_tokens }
	if .Output in delta.present { out.present += {.Output}; out.output_tokens = delta.output_tokens }
	if .Cached_Input in delta.present { out.present += {.Cached_Input}; out.cached_input_tokens = delta.cached_input_tokens }
	if .Total in delta.present { out.present += {.Total}; out.total_tokens = delta.total_tokens }
	if .Reasoning_Output in delta.present { out.present += {.Reasoning_Output}; out.reasoning_output_tokens = delta.reasoning_output_tokens }
	if .Context_Used in delta.present { out.present += {.Context_Used}; out.context_used = delta.context_used }
	if .Context_Window in delta.present { out.present += {.Context_Window}; out.context_window = delta.context_window }
	if .Cost_USD in delta.present { out.present += {.Cost_USD}; out.cost_nano = delta.cost_nano }
	return out
}

@(private)
checked_add_u128 :: proc(a, b: u128) -> (u128, bool) {
	if a > max(u128) - b {
		return 0, false
	}
	return a + b, true
}

// Bank current additive fields into candidate. False on overflow (unchanged caller).
@(private)
bank_current :: proc(cand: ^Slot) -> bool {
	fields := [?]Add_Field{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost}
	for f in fields {
		i := int(f)
		v, present := add_value(cand.cur, f)
		sum, ok := checked_add_u128(cand.banked_sum[i], u128(v) if present else 0)
		if !ok {
			return false
		}
		known := cand.banked_known[i]
		if present {
			if known == max(u32) {
				return false
			}
			known += 1
		}
		cand.banked_sum[i] = sum
		cand.banked_known[i] = known
	}
	return true
}

observe :: proc(l: ^Ledger, key: Key, ev: Event) -> Status {
	if !ledger_ready(l) || !serial_ok(key.serial) {
		return .Invalid_Argument
	}
	if st := key_check(l, key); st != .Applied {
		return st
	}
	slot := &l.slots[key.serial - 1]
	switch slot.phase {
	case .Empty:
		return .Empty
	case .Sealed:
		return .Wrong_Owner if slot.key != key else .Closed
	case .Open:
	}
	if slot.key != key {
		return .Wrong_Owner
	}
	if ev.sequence < slot.sequence {
		return .Stale
	}
	if ev.sequence == slot.sequence {
		if ev.sequence == 0 {
			return .Conflict
		}
		s, ok := canonical_obs(ev)
		if ok && last_matches_obs(slot, ev, s) {
			return .Duplicate
		}
		return .Conflict
	}
	if u64(ev.sequence) > u64(slot.sequence) + 1 {
		return .Gap
	}
	if ev.sequence > MAX_OBS {
		return .Limit
	}
	if ev.kind != .Patch && ev.kind != .Replace && ev.kind != .Reset {
		return .Invalid_Event
	}
	expected_epoch := slot.epoch + 1 if ev.kind == .Reset else slot.epoch
	if ev.epoch != expected_epoch {
		return .Bad_Epoch
	}
	s, st := canonical_sample(ev.usage)
	if st != .Applied {
		return st
	}
	cand := slot^
	switch ev.kind {
	case .Patch:
		cand.cur = patch_sample(cand.cur, s)
	case .Replace:
		cand.cur = s
	case .Reset:
		if !bank_current(&cand) {
			return .Overflow
		}
		cand.epoch += 1
		cand.cur = s
	case .Invalid:
		return .Invalid_Event
	}
	cand.sequence = ev.sequence
	cand.last = Last_Event{present = true, sequence = ev.sequence, epoch = ev.epoch, kind = ev.kind, sample = s}
	slot^ = cand
	return .Applied
}

finish_candidate :: proc(l: ^Ledger, key: Key, rc: Receipt, out: ^Slot) -> Status {
	if out == nil || !ledger_ready(l) || !serial_ok(key.serial) {
		return .Invalid_Argument
	}
	if st := key_check(l, key); st != .Applied {
		return st
	}
	slot := &l.slots[key.serial - 1]
	switch slot.phase {
	case .Empty:
		return .Empty
	case .Sealed:
		if slot.key != key {
			return .Wrong_Owner
		}
		if rc.sequence == slot.sequence {
			s, ok := canonical_fin(rc)
			if ok && last_matches_fin(slot, rc, s) {
				return .Duplicate
			}
			return .Conflict
		}
		return .Closed
	case .Open:
	}
	if slot.key != key {
		return .Wrong_Owner
	}
	if rc.sequence < slot.sequence {
		return .Stale
	}
	if rc.sequence == slot.sequence {
		return .Conflict
	}
	if u64(rc.sequence) > u64(slot.sequence) + 1 {
		return .Gap
	}
	if !mode_legal(rc.disposition, rc.mode) {
		return .Invalid_Event
	}
	_, canon_ok := canonical_fin(rc)
	if (rc.mode == .None || rc.mode == .Discard) && !canon_ok {
		return .Invalid_Event
	}
	if rc.epoch != slot.epoch {
		return .Bad_Epoch
	}
	s, st := canonical_sample(rc.usage)
	if st != .Applied {
		return st
	}
	if rc.mode == .None || rc.mode == .Discard {
		s = {}
	}
	cand := slot^
	switch rc.mode {
	case .None:
	case .Patch:
		cand.cur = patch_sample(cand.cur, s)
	case .Replace:
		cand.cur = s
	case .Discard:
		cand.banked_sum = {}
		cand.banked_known = {}
		cand.cur = {}
	case .Invalid:
		return .Invalid_Event
	}
	cand.phase = .Sealed
	cand.sequence = rc.sequence
	cand.disposition = rc.disposition
	cand.last = Last_Event{present = true, is_finish = true, sequence = rc.sequence, epoch = rc.epoch, disposition = rc.disposition, mode = rc.mode, sample = s}
	out^ = cand
	return .Applied
}

finish :: proc(l: ^Ledger, key: Key, rc: Receipt) -> Status {
	candidate: Slot
	status := finish_candidate(l, key, rc, &candidate)
	if status == .Applied {
		l.slots[key.serial - 1] = candidate
	}
	return status
}

@(private)
row_from_slot :: proc(slot: ^Slot) -> Row {
	row: Row
	row.key = slot.key
	row.disposition = slot.disposition
	row.epoch = slot.epoch
	fields := [?]Add_Field{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost}
	for f in fields {
		i := int(f)
		v, present := add_value(slot.cur, f)
		row.sums[i] = slot.banked_sum[i] + (u128(v) if present else 0)
		row.known[i] = slot.banked_known[i] + (1 if present else 0)
	}
	if .Context_Used in slot.cur.present {
		row.gauge_present += {.Context_Used}
		row.context_used = slot.cur.context_used
	}
	if .Context_Window in slot.cur.present {
		row.gauge_present += {.Context_Window}
		row.context_window = slot.cur.context_window
	}
	return row
}

row_field_complete :: proc(row: Row, f: Add_Field) -> bool {
	if int(f) >= ADD_COUNT {
		return false
	}
	return row.epoch > 0 && row.known[int(f)] == row.epoch
}

read :: proc(l: ^Ledger, serial: u32) -> (Row, Status) {
	if !ledger_ready(l) || !serial_ok(serial) {
		return {}, .Invalid_Argument
	}
	slot := &l.slots[serial - 1]
	switch slot.phase {
	case .Empty:  return {}, .Empty
	case .Open:   return {}, .Pending
	case .Sealed: return row_from_slot(slot), .Applied
	}
	return {}, .Invalid_Argument
}

snapshot :: proc(l: ^Ledger, serial: u32) -> (Snapshot, Status) {
	if !ledger_ready(l) || !serial_ok(serial) {
		return {}, .Invalid_Argument
	}
	slot := &l.slots[serial - 1]
	snap := Snapshot{
		key = slot.key, cur = slot.cur, last = slot.last,
		banked_sum = slot.banked_sum, banked_known = slot.banked_known,
		epoch = slot.epoch, sequence = slot.sequence,
		phase = slot.phase, disposition = slot.disposition,
	}
	return snap, .Applied
}

summary :: proc(l: ^Ledger, filter: Filter) -> (Summary, Status) {
	if !ledger_ready(l) || (filter != .All && filter != .Claude_Code && filter != .Codex) {
		return {}, .Invalid_Argument
	}
	out: Summary
	fields := [?]Add_Field{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost}
	for i in 0 ..< MAX_SLOTS {
		slot := &l.slots[i]
		switch slot.phase {
		case .Empty:
			continue
		case .Open:
			if filter_matches(filter, slot.key.provider) {
				out.pending += 1
			}
		case .Sealed:
			if !filter_matches(filter, slot.key.provider) {
				continue
			}
			out.sealed += 1
			out.disp_counts[int(slot.disposition)] += 1
			row := row_from_slot(slot)
			for f in fields {
				fi := int(f)
				fs := &out.fields[fi]
				sum, ok := checked_add_u128(fs.sum, row.sums[fi])
				if !ok {
					return {}, .Overflow
				}
				fs.sum = sum
				fs.known_intervals += u64(row.known[fi])
				fs.total_intervals += u64(slot.epoch)
				if row_field_complete(row, f) {
					fs.full_rows += 1
				}
			}
		}
	}
	return out, .Applied
}

classify_field :: proc(sum: Summary, f: Add_Field) -> Completeness {
	if int(f) >= ADD_COUNT {
		return .Invalid
	}
	fs := sum.fields[int(f)]
	if fs.known_intervals == 0 {
		return .Absent
	}
	if fs.total_intervals > 0 && fs.known_intervals == fs.total_intervals && sum.pending == 0 {
		return .Complete
	}
	return .Partial
}
