package agentquota

import "core:sync"

// Values use millionths of a percentage point or unit; presence is explicit.
Optional_U64 :: struct { present: bool, value: u64 }
Optional_Bool :: struct { present: bool, value: bool }
Window_Name :: enum u8 { Invalid, Five_Hour, Seven_Day, Primary, Secondary, Billing_Cycle }
Credit_Unit :: enum u8 { Invalid, USD, Provider_Credits }
Freshness :: enum u8 { Invalid, Fresh, Stale }
Window :: struct {
	name: Window_Name,
	duration_seconds: Optional_U64,
	used_percent, remaining_percent: Optional_U64,
	hit: bool,
	reset_ms: Optional_U64,
}
Credits :: struct {
	present: bool,
	unit: Credit_Unit,
	enabled, unlimited: Optional_Bool,
	used, limit, balance, used_percent, reset_ms: Optional_U64,
}
Snapshot :: struct {
	key: Key,
	observed_ms, received_ms: u64,
	freshness: Freshness,
	windows: [2]Window,
	window_count: u8,
	credits: Credits,
	any_limit_hit: bool,
	earliest_reset_ms: Optional_U64,
}
Cleanup :: struct { lost, overrun, reap_failed: bool }
Outcome :: struct { code: Code, snapshot: Snapshot, cleanup: Cleanup }

// read returns a copy; a consumer must reselect its ticket before display.
read :: proc(r: ^Reader, ticket: Ticket) -> Outcome {
	if r == nil { return Outcome{code = .Invalid} }
	sync.atomic_mutex_lock(&r.mutex)
	defer sync.atomic_mutex_unlock(&r.mutex)
	if r.phase == .Empty || ticket != r.ticket { return Outcome{code = .Superseded} }
	if r.phase == .Running || r.phase == .Pending { return Outcome{code = .In_Progress} }
	if r.outcome.code != .Invalid { return r.outcome }
	return Outcome{code = r.cause}
}
