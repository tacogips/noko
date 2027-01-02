#+build darwin
package history

import "core:fmt"
import q "../../../../vendor/raven/quint-odin"

@(private)
Site :: struct {
	path: string,
	row: int,
	seed: q.Value,
}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	if s.seed != nil {
		fmt.eprintf("%s seed %v row %d field %s expected %v actual %v\n", s.path, s.seed, s.row, field, expected, actual)
	} else {
		fmt.eprintf("%s row %d field %s expected %v actual %v\n", s.path, s.row, field, expected, actual)
	}
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
}

@(private)
Judgment :: struct {
	gate, execution, step, verdict, finding: string,
}

@(private)
Input :: struct {
	op, fixture: string,
	row: Judgment,
	kind, edge: string,
}

@(private)
Output :: struct {
	rows: []Judgment,
	visits_g, visits_h, rounds_g, rounds_h: u64,
	violations, missing: []string,
	clear: bool,
	state, refusal: string,
	stop: bool,
}

@(private)
Snapshot :: struct {
	phase: string,
	version, fence: i64,
	output: Output,
}

@(private)
record :: proc(s: Site, label: string, value: q.Value, count: int) -> (value_out: q.Record, success: bool) {
	actual, ok := value.(q.Record)
	if !ok || len(actual) != count {
		return nil, fail(s, label, count, value)
	}
	return actual, true
}

@(private)
field_of :: proc(s: Site, r: q.Record, field: string, $T: typeid) -> (value_out: T, success: bool) {
	value, present := q.record_get(r, field)
	if actual, typed := value.(T); present && typed {return actual, true}
	return {}, fail(s, field, type_info_of(T), value)
}

@(private)
nat :: proc(s: Site, r: q.Record, field: string, $T: typeid) -> (value_out: T, success: bool) {
	value := field_of(s, r, field, q.Big_Int) or_return
	actual, ok := q.big_to_int(value, T)
	if !ok || actual < 0 {return 0, fail(s, field, "nonnegative native integer", string(value))}
	return actual, true
}

@(private)
judgment_of :: proc(s: Site, value: q.Value) -> (value_out: Judgment, success: bool) {
	r := record(s, "judgment", value, 5) or_return
	gate := field_of(s, r, "gate", string) or_return
	execution := field_of(s, r, "execution", string) or_return
	step := field_of(s, r, "stepId", string) or_return
	verdict := field_of(s, r, "verdict", string) or_return
	finding := field_of(s, r, "finding", string) or_return
	return {gate, execution, step, verdict, finding}, true
}

@(private)
input_of :: proc(s: Site, row: q.Record) -> (value_out: Input, success: bool) {
	value := field_of(s, row, "input", q.Record) or_return
	r := record(s, "input", value, 5) or_return
	op := field_of(s, r, "op", string) or_return
	fixture := field_of(s, r, "fixture", string) or_return
	j := field_of(s, r, "row", q.Record) or_return
	judgment := judgment_of(s, j) or_return
	kind := field_of(s, r, "kind", string) or_return
	edge := field_of(s, r, "edge", string) or_return
	input := Input{op, fixture, judgment, kind, edge}
	canonical := Input{op = op}
	switch op {
	case "select": canonical.fixture = fixture
	case "append": canonical.row = judgment
	case "scalar": canonical.kind, canonical.edge = kind, edge
	case "init", "assess", "report", "commit", "rollback", "reopen":
	case: return {}, fail(s, "input.op", "History operation", op)
	}
	if !same(s, "input", canonical, input) {return {}, false}
	return input, true
}

@(private)
compare_rows :: proc(s: Site, r: q.Record, label: string, actual: []Judgment) -> bool {
	expected := field_of(s, r, "rows", q.List) or_return
	if !same(s, label, len(expected), len(actual)) {return false}
	for item, i in expected {
		j := judgment_of(s, item) or_return
		if !same(s, label, j, actual[i]) {return false}
	}
	return true
}

@(private)
compare_strings :: proc(s: Site, r: q.Record, field, label: string, actual: []string) -> bool {
	expected := field_of(s, r, field, q.List) or_return
	if !same(s, label, len(expected), len(actual)) {return false}
	for item, i in expected {
		name, ok := item.(string)
		if !ok {return fail(s, label, "string", item)}
		if !same(s, label, name, actual[i]) {return false}
	}
	return true
}

@(private)
compare_output :: proc(s: Site, value: q.Record, prefix: string, actual: Output) -> bool {
	r := record(s, prefix, value, 11) or_return
	label := proc(prefix, name: string) -> string {return fmt.tprintf("%s.%s", prefix, name)}
	if !compare_rows(s, r, label(prefix, "rows"), actual.rows) {return false}
	for name, i in ([4]string{"visitsG", "visitsH", "roundsG", "roundsH"}) {
		expected := nat(s, r, name, u64) or_return
		values := [4]u64{actual.visits_g, actual.visits_h, actual.rounds_g, actual.rounds_h}
		if !same(s, label(prefix, name), expected, values[i]) {return false}
	}
	if !compare_strings(s, r, "violations", label(prefix, "violations"), actual.violations) ||
	   !compare_strings(s, r, "missing", label(prefix, "missing"), actual.missing) {return false}
	clear := field_of(s, r, "clear", bool) or_return
	state := field_of(s, r, "state", string) or_return
	refusal := field_of(s, r, "refusal", string) or_return
	stop := field_of(s, r, "stop", bool) or_return
	return same(s, label(prefix, "clear"), clear, actual.clear) &&
		same(s, label(prefix, "state"), state, actual.state) &&
		same(s, label(prefix, "refusal"), refusal, actual.refusal) &&
		same(s, label(prefix, "stop"), stop, actual.stop)
}

@(private)
compare_snapshot :: proc(s: Site, r: q.Record, field: string, actual: Snapshot) -> bool {
	value := field_of(s, r, field, q.Record) or_return
	base := record(s, field, value, 4) or_return
	phase := field_of(s, base, "phase", string) or_return
	version := nat(s, base, "version", i64) or_return
	fence := nat(s, base, "fence", i64) or_return
	out := field_of(s, base, "output", q.Record) or_return
	return same(s, fmt.tprintf("%s.phase", field), phase, actual.phase) &&
		same(s, fmt.tprintf("%s.version", field), version, actual.version) &&
		same(s, fmt.tprintf("%s.fence", field), fence, actual.fence) &&
		compare_output(s, out, fmt.tprintf("%s.output", field), actual.output)
}
