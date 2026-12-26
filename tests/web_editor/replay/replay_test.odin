#+test
package main

// The replay driver's own storage and judgments. The model traces are replayed
// by the gate, not here.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
row :: proc(t: ^testing.T, source: string) -> json.Object {
	value, err := json.parse(transmute([]u8)source, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expect(t, err == .None, source)
	return object(value)
}

// The members that no case below varies are the model's neutral input.
@(private = "file")
input :: proc(t: ^testing.T, run: ^Runner, op: string, step_number: int) {
	head := `{"ctx":0,"from":0,"job":0,"profile":"main","revision":0,"asset":0,"change":-1,"ok":true,"last":false,"stage":"durable","step":`
	digits := "0123456789"
	source := strings.concatenate({head, digits[step_number:][:1], `,"op":"`, op, `"}`}, context.temp_allocator)
	step(run, row(t, source))
}

@(test)
step_reads_keep_no_storage :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)

	run, made := new_runner(context.allocator)
	testing.expect(t, made)
	if !made {return}
	input(t, run, "create", 0)
	input(t, run, "launch", 0)
	input(t, run, "issue", 0)
	input(t, run, "settle", 1)
	input(t, run, "issue", 1)
	testing.expect_value(t, run.status, "ok")
	for _ in 0 ..< 4 {
		input(t, run, "step", 0)
		testing.expect_value(t, run.shown, "s0")
		input(t, run, "step", 1)
		testing.expect_value(t, run.shown, "s1")
	}
	input(t, run, "step", 3)
	testing.expect_value(t, run.status, "not_found")
	testing.expect_value(t, run.shown, "")
	input(t, run, "step", 1) // a trace may end on a read
	testing.expect_value(t, run.shown, "s1")
	free(run)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
refuse_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
a_refused_runner_is_no_divergence :: proc(t: ^testing.T) {
	run, made := new_runner(mem.Allocator{procedure = refuse_memory})
	testing.expect(t, !made && run == nil)
}

@(test)
the_first_difference_names_one_field :: proc(t: ^testing.T) {
	run, made := new_runner(context.allocator)
	testing.expect(t, made)
	if !made {return}
	defer free(run)
	start := `{"status":"ok","shown":"","ctxs":[{"present":false,"owner":true,"counter":0,"choice":0,"jobs":[]},{"present":false,"owner":true,"counter":0,"choice":0,"jobs":[]}]}`
	_, found := first_difference(run, row(t, start))
	testing.expect(t, !found)
	input(t, run, "create", 0)
	// The status agrees, so the context is the first difference.
	m, differs := first_difference(run, row(t, start))
	testing.expect(t, differs)
	testing.expect_value(t, m.field, "ctx0.present")
	testing.expect_value(t, m.want, "false")
	testing.expect_value(t, m.got, "true")
	run.status = "conflict"
	m, differs = first_difference(run, row(t, start))
	testing.expect_value(t, m.field, "status")
	testing.expect_value(t, m.want, "ok")
	testing.expect_value(t, m.got, "conflict")
}
