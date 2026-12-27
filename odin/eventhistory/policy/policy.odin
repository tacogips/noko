// Package eventpolicy holds the pure decisions of the historical event and
// reply reads. It imports nothing, so no storage, CLI or provider code can
// reach it. The reader package, its replay runner and the CLI host use it.
package eventpolicy

MIN_LIMIT :: 1
MAX_LIMIT :: 1000
DEFAULT_LIMIT :: 100

limit_ok :: proc "contextless" (limit: int) -> bool {
	return limit >= MIN_LIMIT && limit <= MAX_LIMIT
}

// Decimal u32 in the Rust spelling (an optional leading plus, then digits),
// followed by the inclusive range.
parse_limit :: proc "contextless" (text: string) -> (limit: int, ok: bool) {
	digits := text
	if len(digits) > 0 && digits[0] == '+' {
		digits = digits[1:]
	}
	if len(digits) == 0 {
		return 0, false
	}
	value: u64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		value = value * 10 + u64(c - '0')
		if value > u64(max(u32)) {
			return 0, false
		}
	}
	if value > u64(MAX_LIMIT) || !limit_ok(int(value)) {
		return 0, false
	}
	return int(value), true
}

Kind :: enum u8 {
	Dispatched,
	Skipped,
	Failed,
}

Status :: enum u8 {
	Any,
	Dispatched,
	Skipped,
	Failed,
}

kind_of :: proc "contextless" (tag: string) -> (Kind, bool) {
	switch tag {
	case "dispatched": return .Dispatched, true
	case "skipped": return .Skipped, true
	case "failed": return .Failed, true
	}
	return .Dispatched, false
}

status_of :: proc "contextless" (text: string) -> (Status, bool) {
	switch text {
	case "dispatched": return .Dispatched, true
	case "skipped": return .Skipped, true
	case "failed": return .Failed, true
	}
	return .Any, false
}

matches :: proc "contextless" (status: Status, kind: Kind) -> bool {
	switch status {
	case .Any: return true
	case .Dispatched: return kind == .Dispatched
	case .Skipped: return kind == .Skipped
	case .Failed: return kind == .Failed
	}
	return false
}

// A bounded tail window over the matching records, held in a caller's ring of
// `capacity` slots. Records arrive in physical order.
Window :: struct {
	capacity, count, head: int, // head is the oldest occupied slot
}

window_init :: proc "contextless" (capacity: int) -> (Window, bool) {
	if !limit_ok(capacity) {
		return {}, false
	}
	return Window{capacity = capacity}, true
}

// The slot that receives the next match. A full window gives up its oldest.
window_push :: proc "contextless" (w: ^Window) -> int {
	if w.count < w.capacity {
		slot := (w.head + w.count) % w.capacity
		w.count += 1
		return slot
	}
	slot := w.head
	w.head = (w.head + 1) % w.capacity
	return slot
}

// The slot of the i-th newest retained match, for 0 <= i < count.
window_newest :: proc "contextless" (w: Window, i: int) -> int {
	return (w.head + w.count - 1 - i) % w.capacity
}

// Ordering key of one historical reply row.
Key :: struct {
	created_at, rowid: i64,
}

// a is listed before b: newer creation time, then later rowid.
precedes :: proc "contextless" (a, b: Key) -> bool {
	return a.created_at > b.created_at || (a.created_at == b.created_at && a.rowid > b.rowid)
}

// The historical SQL CASE over the stored outcome, including its ELSE.
summary_state :: proc "contextless" (outcome: string) -> string {
	switch outcome {
	case "pending": return "claimed"
	case "delivered": return "delivered"
	case "rejected", "no_effect": return "rejected"
	}
	return "dispatch_started"
}

// Rows are published only after a complete scan of a source that did not
// change, with no failure.
publishable :: proc "contextless" (complete, stable, failed: bool) -> bool {
	return complete && stable && !failed
}

// The decoded identity excludes mutable receipt fields.
Receipt_Key :: struct {
	source, event, rule: string,
}

Exact_Decision :: enum u8 {
	Invalid,
	Ignore,
	Retain,
	Conflict,
}

// Only matching rows participate in identity validation.
exact_select :: proc "contextless" (wanted, id: string, key: Receipt_Key, envelope_event: string,
	prior: Receipt_Key, has_prior: bool) -> Exact_Decision {
	if wanted == "" {
		return .Invalid
	}
	if id != wanted {
		return .Ignore
	}
	if key.event != envelope_event || (has_prior && key != prior) {
		return .Conflict
	}
	return .Retain
}

Exact_Finish :: enum u8 {
	Refuse,
	Miss,
	Release,
}

exact_finish :: proc "contextless" (publishable, has_candidate: bool) -> Exact_Finish {
	if !publishable {
		return .Refuse
	}
	return has_candidate ? .Release : .Miss
}
