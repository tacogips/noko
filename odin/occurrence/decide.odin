package occurrence

// Pure eligibility, stable keys and the versioned payload encoding. The ledger
// owner in odin/eventstore turns these into one checked effect.

import policy "../eventstore/policy"

ROUTINE_MAX :: 56
SOURCE_PREFIX :: "routine."
KEY_PREFIX :: "at."
KEY_LEN :: 19
SOURCE_MAX :: 64
PAYLOAD_LIMIT :: 1024
PAYLOAD_MAGIC :: "noko-occurrence-1\n"

valid_routine :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > ROUTINE_MAX {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if i == 0 && !alnum {
			return false
		}
		if !alnum && c != '.' && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

// The one source of a routine. Never accepted from a caller.
source_name :: proc "contextless" (routine: string, out: []u8) -> (string, bool) {
	if !valid_routine(routine) || len(out) < len(SOURCE_PREFIX) + len(routine) {
		return "", false
	}
	n := copy(out, SOURCE_PREFIX)
	n += copy(out[n:], routine)
	return string(out[:n]), true
}

// `at.YYYYMMDDTHHMMSSZ` from the selected UTC second.
event_key :: proc "contextless" (secs: i64, out: []u8) -> (string, bool) {
	if len(out) < KEY_LEN {
		return "", false
	}
	tmp: [20]u8
	n := copy(out, KEY_PREFIX)
	n += copy(out[n:], format_compact(secs, tmp[:]))
	return string(out[:n]), true
}

// Inverse of event_key. Only canonical keys parse.
parse_event_key :: proc "contextless" (key: string) -> (secs: i64, ok: bool) {
	if len(key) != KEY_LEN || key[:3] != KEY_PREFIX {
		return 0, false
	}
	k := key[3:]
	if k[8] != 'T' || k[15] != 'Z' {
		return 0, false
	}
	text: [20]u8
	copy(text[0:], k[0:4])
	text[4] = '-'
	copy(text[5:], k[4:6])
	text[7] = '-'
	copy(text[8:], k[6:8])
	text[10] = 'T'
	copy(text[11:], k[9:11])
	text[13] = ':'
	copy(text[14:], k[11:13])
	text[16] = ':'
	copy(text[17:], k[13:15])
	text[19] = 'Z'
	t, err := parse_instant(string(text[:]))
	if err != .None {
		return 0, false
	}
	return t.secs, true
}

// A fresh occurrence must come strictly after the last accepted second, so a
// clock rollback never inserts an older tick.
later_than_history :: proc "contextless" (has_last: bool, last, selected: i64) -> bool {
	return !has_last || selected > last
}

// Facts the ledger owner reloads under its exclusive lock for one eligible
// occurrence. key_same means the stored position, sink binding and payload
// bytes equal this request. foreign_source means the source already exists
// without a binding to this routine.
Ledger_Facts :: struct {
	foreign_source: bool,
	key_found:      bool,
	key_same:       bool,
	position_held:  bool,
	unsettled:      bool,
	cursor:         i64,
	has_last:       bool,
	last:           i64,
}

Ledger_Verdict :: enum u8 {
	Accept,
	Duplicate,
	Conflict,
	Skipped,
	Full,
	Overlap,
	Gap,
	Exhausted,
	Rollback,
	Invalid,
}

// Existing keys are compared first. A changed request conflicts even when its
// new decision would skip. Fresh keys then follow the ordinary receive
// decision and finally the strictly later second rule.
ledger_decide :: proc "contextless" (position: i64, d: Decision, selected: i64, f: Ledger_Facts) -> Ledger_Verdict {
	if f.foreign_source {
		return .Conflict
	}
	if f.key_found {
		return .Duplicate if f.key_same else .Conflict
	}
	switch d {
	case .Skip:
		return .Skipped
	case .Reject_Full:
		return .Full
	case .Start, .Cancel_And_Start, .Enqueue:
	}
	switch policy.receive_decide(position, policy.Receive_Facts{cursor = f.cursor, position_held = f.position_held, unsettled = f.unsettled}) {
	case .Invalid, .Duplicate:
		return .Invalid
	case .Conflict:
		return .Conflict
	case .Overlap:
		return .Overlap
	case .Gap:
		return .Gap
	case .Exhausted:
		return .Exhausted
	case .Accept:
	}
	if !later_than_history(f.has_last, f.last, selected) {
		return .Rollback
	}
	return .Accept
}

Outcome :: enum u8 {
	No_Match,
	Stale,
	Eligible,
}

outcome_name :: proc "contextless" (o: Outcome) -> string {
	switch o {
	case .No_Match:
		return "no_match"
	case .Stale:
		return "stale"
	case .Eligible:
		return "eligible"
	}
	return "no_match"
}

Input :: struct {
	routine:  string,
	zone_id:  string,
	expr:     string, // normalized six field expression
	observed: Instant,
	zone:     Zone,
	binding:  Layer,
	workflow: Layer,
	counts:   Counts,
}

Evaluation :: struct {
	outcome:   Outcome,
	schedule:  Schedule,
	selected:  i64,
	age:       i64, // whole seconds, floored
	resolved:  Resolved,
	decision:  Decision,
	projected: Counts,
	work:      Work,
}

// Never reads a clock. The observation and counts are inputs.
evaluate :: proc(in_: Input) -> (ev: Evaluation, err: Error) {
	if !valid_routine(in_.routine) {
		return {}, .Invalid_Field_Value
	}
	ev.schedule = parse_schedule(in_.expr) or_return
	ev.resolved = resolve(in_.binding, in_.workflow) or_return
	secs, found := previous_occurrence(&ev.schedule, in_.zone, in_.observed, &ev.work) or_return
	if !found {
		ev.outcome = .No_Match
		return ev, .None
	}
	ev.selected = secs
	age := in_.observed.secs - secs
	ev.age = age
	if age > MAX_AGE_SECONDS || (age == MAX_AGE_SECONDS && in_.observed.nanos > 0) {
		ev.outcome = .Stale
		return ev, .None
	}
	ev.outcome = .Eligible
	ev.decision, ev.projected = admit(ev.resolved, in_.counts)
	return ev, .None
}

Payload_Fields :: struct {
	routine:   string,
	zone_id:   string,
	schedule:  Schedule,
	selected:  i64,
	resolved:  Resolved,
	counts:    Counts,
	decision:  Decision,
	projected: Counts,
}

// Fixed field order, length framed strings, little endian integers. The
// observation instant is not part of it.
payload_encode :: proc "contextless" (out: []u8, f: Payload_Fields) -> (n: int, ok: bool) {
	put_bytes :: proc "contextless" (out: []u8, n: ^int, data: []u8) -> bool {
		if n^ + len(data) > len(out) {
			return false
		}
		copy(out[n^:], data)
		n^ += len(data)
		return true
	}
	put_int :: proc "contextless" (out: []u8, n: ^int, v: u64, width: int) -> bool {
		if n^ + width > len(out) {
			return false
		}
		for i in 0 ..< width {
			out[n^ + i] = u8(v >> (u64(i) * 8))
		}
		n^ += width
		return true
	}
	put_text :: proc "contextless" (out: []u8, n: ^int, s: string) -> bool {
		return put_int(out, n, u64(len(s)), 2) && put_bytes(out, n, transmute([]u8)s)
	}
	put_bytes(out, &n, transmute([]u8)string(PAYLOAD_MAGIC)) or_return
	put_text(out, &n, f.routine) or_return
	put_int(out, &n, f.schedule.seconds, 8) or_return
	put_int(out, &n, f.schedule.minutes, 8) or_return
	put_int(out, &n, u64(f.schedule.hours), 4) or_return
	put_int(out, &n, u64(f.schedule.days_of_month), 4) or_return
	put_int(out, &n, u64(f.schedule.months), 2) or_return
	put_int(out, &n, u64(f.schedule.days_of_week), 1) or_return
	put_int(out, &n, 1 if f.schedule.dom_restricted else 0, 1) or_return
	put_int(out, &n, 1 if f.schedule.dow_restricted else 0, 1) or_return
	put_text(out, &n, f.zone_id) or_return
	put_int(out, &n, u64(f.selected), 8) or_return
	put_int(out, &n, u64(f.resolved.policy), 1) or_return
	put_int(out, &n, u64(f.resolved.origin), 1) or_return
	put_int(out, &n, u64(f.resolved.max_queued), 4) or_return
	put_int(out, &n, u64(f.resolved.max_concurrent), 4) or_return
	put_int(out, &n, u64(f.counts.active), 4) or_return
	put_int(out, &n, u64(f.counts.queued), 4) or_return
	put_int(out, &n, u64(f.decision), 1) or_return
	put_int(out, &n, u64(f.projected.active), 4) or_return
	put_int(out, &n, u64(f.projected.queued), 4) or_return
	return n, true
}
