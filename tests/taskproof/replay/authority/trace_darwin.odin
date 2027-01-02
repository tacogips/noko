#+build darwin
package authority

import "core:fmt"
import "core:crypto/ed25519"
import "core:mem"
import "core:strconv"
import tc "../../../../odin/taskcommand"
import q "../../../../vendor/raven/quint-odin"

@(private)
Location :: struct {
	path: string,
	row: int,
}

@(private)
difference :: proc(loc: Location, field: string, expected, actual: any) -> bool {
	fmt.eprintf("%s row %d field %s expected %v actual %v\n", loc.path, loc.row, field, expected, actual)
	return false
}

@(private)
get :: proc(loc: Location, r: q.Record, name: string, $T: typeid) -> (value: T, ok: bool) {
	raw, found := q.record_get(r, name)
	if found {
		when T == i64 || T == int {
			if number, numeric := raw.(q.Big_Int); numeric {
				value, ok = q.big_to_int(number, T)
				if ok {return}
			}
		} else {
			value, ok = raw.(T)
			if ok {return}
		}
	}
	return {}, difference(loc, name, typeid_of(T), raw)
}

@(private)
Input :: struct {
	op, mode, binding, cut, step: string,
	actor, ordinal, prefix, suffix, plan_length: int,
	signature, approved, compose: bool,
	wall, final_wall, elapsed, ttl, expiry: i64,
}

@(private)
decode_input :: proc(loc: Location, r: q.Record) -> (input: Input, ok: bool) {
	if len(r) != 18 {return {}, difference(loc, "input.fields", 18, len(r))}
	i: Input
	i.op = get(loc, r, "op", string) or_return
	i.mode = get(loc, r, "mode", string) or_return
	i.actor = get(loc, r, "actor", int) or_return
	i.signature = get(loc, r, "signature", bool) or_return
	i.approved = get(loc, r, "approved", bool) or_return
	i.binding = get(loc, r, "binding", string) or_return
	i.wall = get(loc, r, "wall", i64) or_return
	i.final_wall = get(loc, r, "finalWall", i64) or_return
	i.elapsed = get(loc, r, "elapsed", i64) or_return
	i.ttl = get(loc, r, "ttl", i64) or_return
	i.expiry = get(loc, r, "approvalEnd", i64) or_return
	i.cut = get(loc, r, "cut", string) or_return
	i.step = get(loc, r, "stepName", string) or_return
	i.compose = get(loc, r, "compose", bool) or_return
	i.ordinal = get(loc, r, "ordinal", int) or_return
	i.prefix = get(loc, r, "prefixVisits", int) or_return
	i.suffix = get(loc, r, "suffixVisits", int) or_return
	i.plan_length = get(loc, r, "planLength", int) or_return
	if i.actor < 0 || i.actor > 2 || ((i.op == "prompt" || i.op == "transfer") && i.actor == 0) {
		return {}, difference(loc, "input.actor", "valid actor for operation", i.actor)
	}
	for w in ([?]i64{i.wall, i.final_wall, i.expiry}) {
		if w < 0 || w > 200*SECOND {return {}, difference(loc, "input.clock", "0..200 seconds", w)}
	}
	if i.ttl < 0 || i.ttl > 200*SECOND {
		return {}, difference(loc, "input.ttl", "0..200 seconds", i.ttl)
	}
	return i, true
}

// The SQL projection is independent of the ITF. Compare recursively so an
// ordered output or a nested slot mismatch identifies its first field.
@(private)
compare :: proc(loc: Location, field: string, expected: q.Value, actual: tc.Json) -> bool {
	#partial switch value in expected {
	case bool:
		if actual.kind == .Bool && actual.boolean == value {return true}
	case string:
		if actual.kind == .String && actual.text == value {return true}
	case q.Big_Int:
		n, ok := q.to_i64(value)
		m, valid := strconv.parse_i64(actual.text)
		if actual.kind == .Number && ok && valid && n == m {return true}
	case q.Record:
		if actual.kind != .Object || len(value) != len(actual.keys) {
			return difference(loc, field, value, actual)
		}
		for item in value {
			child, found := tc.json_get(actual, item.name)
			path := fmt.tprintf("%s.%s", field, item.name)
			if !found {return difference(loc, path, item.value, "<missing>")}
			if !compare(loc, path, item.value, child) {return false}
		}
		return true
	case q.List:
		if actual.kind != .Array || len(value) != len(actual.items) {
			return difference(loc, field, value, actual)
		}
		for item, index in value {
			if !compare(loc, fmt.tprintf("%s[%d]", field, index), item, actual.items[index]) {return false}
		}
		return true
	case:
	}
	switch actual.kind {
	case .String, .Number: return difference(loc, field, expected, actual.text)
	case .Bool: return difference(loc, field, expected, actual.boolean)
	case .Null: return difference(loc, field, expected, "null")
	case .Array, .Object:
	}
	return difference(loc, field, expected, actual)
}

@(private)
compare_json :: proc(loc: Location, field: string, expected: q.Record, actual: string, a: mem.Allocator) -> bool {
	parsed, ok := tc.json_parse(actual, a)
	if !ok {return difference(loc, field, "valid JSON projection", actual)}
	return compare(loc, field, expected, parsed)
}

check_trace :: proc(path: string, trace: ^q.Trace, allocator: mem.Allocator) -> bool {
	loc := Location{path, 0}
	if trace == nil || len(trace.states) == 0 {return difference(loc, "states", "nonempty trace", 0)}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	run: Replay
	defer ed25519.private_key_clear(&run.signing)
	defer clear_approvals(&run)
	opened := store_open(&run.store, a)
	ok := opened
	if !opened {difference(loc, "fixture.store", "open private database", "failed")}
	if opened {
		for value, row in trace.states {
			loc.row = row
			if !check_row(&run, loc, value) {ok = false; break}
		}
	}
	clean := store_close(&run.store)
	return (clean || difference(loc, "fixture.cleanup", "removed private database", "failed")) && ok
}

@(private)
check_row :: proc(run: ^Replay, loc: Location, value: q.Value) -> bool {
	r, is_record := value.(q.Record)
	if !is_record || len(r) != 4 {return difference(loc, "state.fields", 4, len(r))}
	input := get(loc, r, "input", q.Record) or_return
	db := get(loc, r, "db", q.Record) or_return
	host := get(loc, r, "host", q.Record) or_return
	reply := get(loc, r, "reply", q.Record) or_return
	i := decode_input(loc, input) or_return
	if (loc.row == 0) != (i.op == "init") {
		return difference(loc, "input.op", "init at first row only", i.op)
	}
	before: string
	before_publication: string
	if i.op != "init" {
		fingerprint, read := durable_rows(&run.store)
		if !read {return difference(loc, "db.before", "durable rows", "read failed")}
		before = fingerprint
	}
	if i.op == "save" && i.cut == "failed_report" {
		fingerprint, read := durable_rows(&run.store, omit_publication_marker = true)
		if !read {return difference(loc, "db.before", "durable rows at publication cut", "read failed")}
		before_publication = fingerprint
	}
	actual, failure := apply(run, i)
	if failure != "" {return difference(loc, fmt.tprintf("operation.%s", i.op), "successful fixture operation", failure)}
	a := run.store.allocator
	reply_json := fmt.tprintf(`{{"disposition":"%s","refusal":"%s","decision":"%s","exitCode":%d,"consumed":%v}}`,
		actual.disposition, actual.refusal, actual.decision, actual.code, actual.consumed)
	if !compare_json(loc, "reply", reply, reply_json, a) {return false}
	durable, read := durable_json(run)
	if !read {return difference(loc, "db", "durable projection", "read failed")}
	if !compare_json(loc, "db", db, durable, a) {return false}
	if before != "" && read_only_operation(i, actual) {
		publication_cut := before_publication != "" && actual.disposition == "Rolled_Back"
		if publication_cut {before = before_publication}
		after, read_after := durable_rows(&run.store, omit_publication_marker = publication_cut)
		if !read_after {return difference(loc, "db.after", "durable rows", "read failed")}
		if before != after {return difference(loc, "db.durableRows", before, after)}
	}
	projected, projected_ok := host_json(run)
	if !projected_ok {return difference(loc, "host", "host projection", "read failed")}
	return compare_json(loc, "host", host, projected, a)
}
