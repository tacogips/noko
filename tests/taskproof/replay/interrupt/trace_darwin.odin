#+build darwin
package interrupt

import "core:fmt"
import "core:mem"
import "core:reflect"
import q "../../../../vendor/raven/quint-odin"

@(private)
Row :: struct {
	path: string,
	index: int,
}

@(private)
different :: proc(row: Row, field: string, expected, actual: any) -> bool {
	fmt.eprintf("%s row=%d field=%s expected=%v actual=%v\n", row.path, row.index, field, expected, actual)
	return false
}

@(private)
Input :: struct {
	op, mode, actionName, binding, cut: string,
	actor, wall, tick, stored: i64,
	escalation, localBackend: bool,
}

@(private)
Pin :: struct {
	cause: string,
	ordinal, wall, idle, at: i64,
}

@(private)
Outcome :: struct {
	status, state, failure: string,
	exitCode, stops: i64,
}

@(private)
State :: struct {
	mode, actionName, stage: string,
	escalation, localBackend: bool,
	owner, attempts, entries, version, fence, ordinal: i64,
	pending, cancelled, lost: bool,
	expiry, wall, tick, anchorWall, anchorTick, pollWall, pollTick: i64,
	polled, wallSound, tickSound: bool,
	elapsed, idle: i64,
	known, warning: bool,
	pin: Pin,
	stopped: bool,
	accepted, publications: i64,
	ownerLoss: bool,
	outcome: Outcome,
}

@(private)
Reply :: struct {
	disposition, refusal: string,
}

@(private)
Trace_Row :: struct {
	input: Input,
	reply: Reply,
	state: State,
}

@(private)
decode :: proc(row: Row, value: q.Value, target: any, path: string) -> bool {
	switch target.id {
	case string:
		v, ok := value.(string)
		if !ok {return different(row, path, "string", value)}
		(^string)(target.data)^ = v
	case bool:
		v, ok := value.(bool)
		if !ok {return different(row, path, "bool", value)}
		(^bool)(target.data)^ = v
	case i64:
		number, is_integer := value.(q.Big_Int)
		v, fits := q.to_i64(number)
		if !is_integer || !fits {return different(row, path, "i64", value)}
		(^i64)(target.data)^ = v
	case:
		record, ok := value.(q.Record)
		if !ok {return different(row, path, "record", value)}
		names := reflect.struct_field_names(target.id)
		for field in names {
			name := fmt.tprintf("%s.%s", path, field)
			item, found := q.record_get(record, field)
			if !found {return different(row, name, "present", "missing")}
			if !decode(row, item, reflect.struct_field_value_by_name(target, field), name) {return false}
		}
		if len(record) != len(names) {return different(row, path, len(names), len(record))}
	}
	return true
}

@(private)
compare :: proc(row: Row, expected, actual: any, path: string) -> bool {
	if expected.id != actual.id {return different(row, path, expected.id, actual.id)}
	switch expected.id {
	case string:
		if expected.(string) != actual.(string) {return different(row, path, expected, actual)}
	case bool:
		if expected.(bool) != actual.(bool) {return different(row, path, expected, actual)}
	case i64:
		if expected.(i64) != actual.(i64) {return different(row, path, expected, actual)}
	case:
		for name in reflect.struct_field_names(expected.id) {
			if !compare(row, reflect.struct_field_value_by_name(expected, name),
			   reflect.struct_field_value_by_name(actual, name), fmt.tprintf("%s.%s", path, name)) {return false}
		}
	}
	return true
}

check_trace :: proc(path: string, trace: ^q.Trace, allocator: mem.Allocator) -> bool {
	if trace == nil || len(trace.states) == 0 {
		return different({path, 0}, "states", "nonempty", "missing or empty")
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = context.allocator

	fixture: Fixture
	if !open_fixture(&fixture) {
		closed := close_fixture(&fixture)
		return different({path, 0}, "fixture", "private seeded store",
			fmt.tprintf("setup failed (cleanup=%v)", closed))
	}
	result := replay(path, trace, &fixture)
	clean := close_fixture(&fixture)
	if !clean {return different({path, len(trace.states) - 1}, "fixture.cleanup", "success", "failed")}
	return result
}

@(private)
replay :: proc(path: string, trace: ^q.Trace, fixture: ^Fixture) -> bool {
	previous_image: string
	for value, index in trace.states {
		row := Row{path, index}
		decoded: Trace_Row
		if !decode(row, value, any{&decoded, typeid_of(Trace_Row)}, "row") {return false}
		if index == 0 {
			if !compare(row, Input{op = "init"}, decoded.input, "input") {return false}
		} else if decoded.input.op == "init" {
			return different(row, "input.op", "non-init operation", decoded.input.op)
		}
		reply, problem := drive(fixture, decoded.input)
		if problem != "" {
			return different(row, "input.op", decoded.input.op, problem)
		}
		if !compare(row, decoded.reply, reply, "reply") {return false}
		observation, read_problem := observe(fixture)
		if read_problem != "" {return different(row, "store", "consistent native projection", read_problem)}
		if !compare(row, decoded.state, observation.world, "state") {return false}
		image, image_error := durable_image(fixture)
		if image_error != "" {return different(row, "store.image", "readable", image_error)}
		if (decoded.input.op == "reopen" || reply.disposition == "Refused") && previous_image != image {
			return different(row, "store.image", previous_image, image)
		}
		previous_image = image
		fixture.last = observation
	}
	return true
}
