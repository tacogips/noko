package witness

import q "../../../vendor/raven/quint-odin"

Family :: enum {Delivery, Refill}

Key :: struct {
	serial: u32,
	item: int,
	attempt: u32,
}

Action :: struct {
	op, lane, mode, cost, tamper: string,
	outcome, digest, missing: string,
	at, selected_at, value, engine_id, seq: u64,
	owner, epoch, grant, binding, token: u64,
	route, session, ordinal, size, width, limit: u32,
	slot: int,
	key: Key,
	teardown, lost, cancelled, clipped, terminal_receipt, cleanup_ok, tools_ran: bool,
}

Delivery_Fields := [?]string{
	"op", "slot", "key", "now", "owner", "epoch", "grant", "binding", "ordinal", "seq", "token",
	"route", "outcome", "digest", "lost", "cancelled", "missing", "selectedAt", "lane", "clipped",
	"costUnits", "terminalReceipt", "cleanupOK", "toolsRan",
}
Refill_Fields := [?]string{
	"op", "slot", "key", "at", "value", "mode", "cost", "route", "session", "teardown", "engineId",
	"lane", "size", "width", "limit", "tamper",
}

decode_key :: proc(v: q.Value) -> (key: Key, err: q.Decode_Error) {
	fields := [?]string{"serial", "item", "attempt"}
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, fields[:]) or_return
	key.serial = q.expect_int(q.field_value(r, "serial"), u32) or_return
	key.item = q.expect_int(q.field_value(r, "item"), int) or_return
	key.attempt = q.expect_int(q.field_value(r, "attempt"), u32) or_return
	return
}

// The action borrows strings from row. Callers must keep the trace alive.
decode_action :: proc(row: q.Record, family: Family) -> (act: Action, err: q.Decode_Error) {
	fields := [?]string{"inp", "s"}
	q.require_exact_fields(row, fields[:]) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, Delivery_Fields[:] if family == .Delivery else Refill_Fields[:]) or_return
	act.op = q.expect_string(q.field_value(r, "op")) or_return
	act.lane = q.expect_string(q.field_value(r, "lane")) or_return
	act.key = decode_key(q.field_value(r, "key")) or_return
	act.slot = q.expect_int(q.field_value(r, "slot"), int) or_return
	act.route = q.expect_int(q.field_value(r, "route"), u32) or_return
	if act.slot < -1 || act.slot > 1 || act.key.item < -2 || act.key.item > 253 {
		return {}, q.Decode_Fault{.Type_Mismatch, "slot or item outside watchproof bounds", 0}
	}
	if family == .Delivery {
		act.at = q.expect_int(q.field_value(r, "now"), u64) or_return
		act.selected_at = q.expect_int(q.field_value(r, "selectedAt"), u64) or_return
		act.value = q.expect_int(q.field_value(r, "costUnits"), u64) or_return
		act.seq = q.expect_int(q.field_value(r, "seq"), u64) or_return
		act.owner = q.expect_int(q.field_value(r, "owner"), u64) or_return
		act.epoch = q.expect_int(q.field_value(r, "epoch"), u64) or_return
		act.grant = q.expect_int(q.field_value(r, "grant"), u64) or_return
		act.binding = q.expect_int(q.field_value(r, "binding"), u64) or_return
		act.token = q.expect_int(q.field_value(r, "token"), u64) or_return
		act.ordinal = q.expect_int(q.field_value(r, "ordinal"), u32) or_return
		act.outcome = q.expect_string(q.field_value(r, "outcome")) or_return
		act.digest = q.expect_string(q.field_value(r, "digest")) or_return
		act.missing = q.expect_string(q.field_value(r, "missing")) or_return
		act.lost = q.expect_bool(q.field_value(r, "lost")) or_return
		act.cancelled = q.expect_bool(q.field_value(r, "cancelled")) or_return
		act.clipped = q.expect_bool(q.field_value(r, "clipped")) or_return
		act.terminal_receipt = q.expect_bool(q.field_value(r, "terminalReceipt")) or_return
		act.cleanup_ok = q.expect_bool(q.field_value(r, "cleanupOK")) or_return
		act.tools_ran = q.expect_bool(q.field_value(r, "toolsRan")) or_return
	} else {
		act.at = q.expect_int(q.field_value(r, "at"), u64) or_return
		act.value = q.expect_int(q.field_value(r, "value"), u64) or_return
		act.engine_id = q.expect_int(q.field_value(r, "engineId"), u64) or_return
		act.session = q.expect_int(q.field_value(r, "session"), u32) or_return
		act.size = q.expect_int(q.field_value(r, "size"), u32) or_return
		act.width = q.expect_int(q.field_value(r, "width"), u32) or_return
		act.limit = q.expect_int(q.field_value(r, "limit"), u32) or_return
		act.mode = q.expect_string(q.field_value(r, "mode")) or_return
		act.cost = q.expect_string(q.field_value(r, "cost")) or_return
		act.tamper = q.expect_string(q.field_value(r, "tamper")) or_return
		act.teardown = q.expect_bool(q.field_value(r, "teardown")) or_return
	}
	return
}

Trace_Row :: struct {
	kind: string,
	key: Key,
	sample, epoch, engine_id, usage_id, units: u64,
	issued_count, route, session: u32,
	cost: string,
	teardown: bool,
}

decode_row :: proc(r: q.Record) -> (row: Trace_Row, err: q.Decode_Error) {
	fields := [?]string{
		"kind", "key", "sample", "epoch", "engineId", "usageId", "units",
		"issuedCount", "route", "session", "cost", "teardown",
	}
	q.require_exact_fields(r, fields[:]) or_return
	row.kind = q.expect_string(q.field_value(r, "kind")) or_return
	row.key = decode_key(q.field_value(r, "key")) or_return
	row.sample = q.expect_int(q.field_value(r, "sample"), u64) or_return
	row.epoch = q.expect_int(q.field_value(r, "epoch"), u64) or_return
	row.engine_id = q.expect_int(q.field_value(r, "engineId"), u64) or_return
	row.usage_id = q.expect_int(q.field_value(r, "usageId"), u64) or_return
	row.units = q.expect_int(q.field_value(r, "units"), u64) or_return
	row.issued_count = q.expect_int(q.field_value(r, "issuedCount"), u32) or_return
	row.route = q.expect_int(q.field_value(r, "route"), u32) or_return
	row.session = q.expect_int(q.field_value(r, "session"), u32) or_return
	row.cost = q.expect_string(q.field_value(r, "cost")) or_return
	row.teardown = q.expect_bool(q.field_value(r, "teardown")) or_return
	return
}

Head :: struct {
	rev: u64,
	issued, nudges, replacements: u32,
	rows: q.List,
}

decode_head :: proc(state: q.Record) -> (head: Head, err: q.Decode_Error) {
	fields := [?]string{"rev", "i", "n", "r", "rows"}
	r := q.expect_record(q.field_value(state, "head")) or_return
	q.require_exact_fields(r, fields[:]) or_return
	head.rev = q.expect_int(q.field_value(r, "rev"), u64) or_return
	head.issued = q.expect_int(q.field_value(r, "i"), u32) or_return
	head.nudges = q.expect_int(q.field_value(r, "n"), u32) or_return
	head.replacements = q.expect_int(q.field_value(r, "r"), u32) or_return
	head.rows = q.expect_list(q.field_value(r, "rows")) or_return
	if head.rev != u64(len(head.rows)) {
		return {}, q.Decode_Fault{.Type_Mismatch, "watchproof head revision differs from its row count", 0}
	}
	return
}
