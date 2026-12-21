package main

import "core:mem"
import q "../../../vendor/raven/quint-odin"

// Every row of the model alphabet. Row 0 is no row. The numbers follow stable ID order.
ROW_COUNT :: 4

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// Input is the model action with all of its arguments. Strings borrow from the trace.
Input :: struct {
	op:                              string,
	alias, target, scope, want, req: i64,
	exec:                            bool,
}

decode_input :: proc(row: q.Record) -> (input: Input, err: q.Decode_Error) {
	record := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(record, {"op", "alias", "target", "scope", "want", "req", "exec"}) or_return
	input.op = q.expect_string(q.field_value(record, "op")) or_return
	input.alias = q.expect_int(q.field_value(record, "alias"), i64) or_return
	input.target = q.expect_int(q.field_value(record, "target"), i64) or_return
	input.scope = q.expect_int(q.field_value(record, "scope"), i64) or_return
	input.want = q.expect_int(q.field_value(record, "want"), i64) or_return
	input.req = q.expect_int(q.field_value(record, "req"), i64) or_return
	input.exec = q.expect_bool(q.field_value(record, "exec")) or_return
	switch input.op {
	case "init", "register", "share", "select", "edit", "revoke", "discover", "recheck":
	case:
		return {}, fault("unknown operation")
	}
	if input.alias < 0 || input.alias > 3 || input.target < 0 || input.target > ROW_COUNT || input.scope < 0 || input.scope > 2 || input.want < 0 || input.want > ROW_COUNT || input.req < 0 || input.req > 2 {
		return {}, fault("input outside model alphabet")
	}
	return
}

// Expected is the model state after the action. Lists are bounded by the row table.
Expected :: struct {
	status:                              string,
	gd, gr, shared, alias_fetch:         bool,
	pulls, edits, rev, sel, sel_rev:     i64,
	sel_gd, sel_gr:                      bool,
	vis, exe:                            [ROW_COUNT]i64,
	vis_n, exe_n:                        int,
	reasons, contracts:                  [ROW_COUNT]string,
	reasons_n, contracts_n:              int,
	pre:                                 i64,
	pgd, pgr:                            bool,
}

decode_ints :: proc(value: q.Value, out: ^[ROW_COUNT]i64) -> (n: int, err: q.Decode_Error) {
	items := q.expect_list(value) or_return
	if len(items) > ROW_COUNT {
		return 0, fault("list longer than the row table")
	}
	for item, i in items {
		out[i] = q.expect_int(item, i64) or_return
	}
	n = len(items)
	return
}

decode_strings :: proc(value: q.Value, out: ^[ROW_COUNT]string) -> (n: int, err: q.Decode_Error) {
	items := q.expect_list(value) or_return
	if len(items) > ROW_COUNT {
		return 0, fault("list longer than the row table")
	}
	for item, i in items {
		out[i] = q.expect_string(item) or_return
	}
	n = len(items)
	return
}

decode_state :: proc(row: q.Record) -> (state: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, {"s", "inp"}) or_return
	record := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(
		record,
		{"status", "gd", "gr", "shared", "pulls", "alias_fetch", "edits", "rev", "sel", "sel_rev", "sel_gd", "sel_gr", "vis", "exe", "reasons", "contracts", "pre", "pgd", "pgr"},
	) or_return
	state.status = q.expect_string(q.field_value(record, "status")) or_return
	state.gd = q.expect_bool(q.field_value(record, "gd")) or_return
	state.gr = q.expect_bool(q.field_value(record, "gr")) or_return
	state.shared = q.expect_bool(q.field_value(record, "shared")) or_return
	state.pulls = q.expect_int(q.field_value(record, "pulls"), i64) or_return
	state.alias_fetch = q.expect_bool(q.field_value(record, "alias_fetch")) or_return
	state.edits = q.expect_int(q.field_value(record, "edits"), i64) or_return
	state.rev = q.expect_int(q.field_value(record, "rev"), i64) or_return
	state.sel = q.expect_int(q.field_value(record, "sel"), i64) or_return
	state.sel_rev = q.expect_int(q.field_value(record, "sel_rev"), i64) or_return
	state.sel_gd = q.expect_bool(q.field_value(record, "sel_gd")) or_return
	state.sel_gr = q.expect_bool(q.field_value(record, "sel_gr")) or_return
	state.vis_n = decode_ints(q.field_value(record, "vis"), &state.vis) or_return
	state.exe_n = decode_ints(q.field_value(record, "exe"), &state.exe) or_return
	state.reasons_n = decode_strings(q.field_value(record, "reasons"), &state.reasons) or_return
	state.contracts_n = decode_strings(q.field_value(record, "contracts"), &state.contracts) or_return
	state.pre = q.expect_int(q.field_value(record, "pre"), i64) or_return
	state.pgd = q.expect_bool(q.field_value(record, "pgd")) or_return
	state.pgr = q.expect_bool(q.field_value(record, "pgr")) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Input, q.Decode_Error) {
	return decode_input(row)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (Expected, q.Decode_Error) {
	return decode_state(row)
}
