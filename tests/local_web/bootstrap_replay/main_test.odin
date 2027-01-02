#+test
package main

// The replay's own storage: what a read decodes is released within the step,
// and a refused allocation observes nothing.

import "core:encoding/json"
import "core:mem"
import "core:testing"

@(private = "file") READ :: `{"op":"read","hostOffset":0}`
@(private = "file") FOREIGN_READ :: `{"op":"read","hostOffset":1}`
@(private = "file") STOP :: `{"op":"stop"}`
@(private = "file") FIRST :: `{"op":"launch","requested":0,"assigned":4100,"granted":false,` +
	`"mounts":{"writes":false,"editor":false,"editorWrite":false,"workers":false,"workersWrite":false}}`
@(private = "file") SECOND :: `{"op":"launch","requested":8787,"assigned":0,"granted":false,` +
	`"mounts":{"writes":true,"editor":true,"editorWrite":true,"workers":true,"workersWrite":true}}`

// Fails the fail_at-th request for storage, counted from one, and passes the
// rest to `inner`. Zero never fails.
@(private = "file")
Refusing :: struct {
	inner:             mem.Allocator,
	fail_at, requests: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.requests += 1
		if f.requests == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
apply :: proc(t: ^testing.T, run: ^Runner, source: string) -> bool {
	value, err := json.parse_string(source, json.DEFAULT_SPECIFICATION, true)
	testing.expect_value(t, err, json.Error.None)
	defer json.destroy_value(value)
	return step(run, object(value, "input"))
}

@(private = "file")
expect_labels :: proc(t: ^testing.T, labels: Labels, want: []string) {
	labels := labels
	testing.expect_value(t, int(labels.count), len(want))
	if int(labels.count) != len(want) {return}
	lo := 0
	for text, i in want {
		hi := int(labels.ends[i])
		testing.expect_value(t, string(labels.bytes[lo:hi]), text)
		lo = hi
	}
}

@(test)
replayed_reads_own_no_storage :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	run := Runner{revision = 2, scratch = mem.tracking_allocator(&track)}

	testing.expect(t, apply(t, &run, FIRST))
	for _ in 0 ..< 2 {
		testing.expect(t, apply(t, &run, READ))
		testing.expect_value(t, run.shown.status, 200)
		expect_labels(t, run.shown.capabilities, {"workflows"})
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	testing.expect(t, apply(t, &run, FOREIGN_READ))
	testing.expect_value(t, run.shown.status, 403)
	expect_labels(t, run.shown.capabilities, {})
	testing.expect(t, apply(t, &run, STOP) && apply(t, &run, READ))
	testing.expect_value(t, run.refused, "no_listener")
	testing.expect(t, apply(t, &run, SECOND) && apply(t, &run, READ))
	testing.expect_value(t, run.shown.status, 200)
	expect_labels(t, run.shown.capabilities,
		{"workflows", "instance-actions", "workflow-editor", "workflow-editor-write", "workers", "workers-write"})
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// One read with the scratch request `fail_at` refused; 0 refuses none.
@(private = "file")
Read_Attempt :: struct {
	fail_at:  int,
	reached:  bool, // the refused request was made
	observed: bool,
	blank:    bool, // nothing of a document is shown
	clean:    bool, // status 200 with exactly the granted labels
}

// Every request the clean read makes, refused in turn, observes nothing; the
// next index is never requested and reads the document.
@(private = "file")
swept :: proc(requests: int, attempts: []Read_Attempt) -> bool {
	if requests < 1 || len(attempts) != requests + 1 {
		return false
	}
	for attempt, i in attempts {
		if attempt.fail_at != i + 1 {
			return false
		}
		if i < requests {
			if !attempt.reached || attempt.observed || !attempt.blank {
				return false
			}
		} else if attempt.reached || !attempt.observed || !attempt.clean {
			return false
		}
	}
	return true
}

@(private = "file")
read_attempt :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, fail_at: int) -> (attempt: Read_Attempt, requests: int) {
	f := Refusing{inner = mem.tracking_allocator(track), fail_at = fail_at}
	run := Runner{revision = 2, scratch = mem.Allocator{refusing_proc, &f}}
	testing.expect(t, apply(t, &run, FIRST))
	observed := apply(t, &run, READ)
	want := Labels{count = 1}
	want.ends[0] = u8(copy(want.bytes[:], "workflows"))
	testing.expectf(t, len(track.allocation_map) == 0, "request %d: %d blocks", fail_at, len(track.allocation_map))
	return {
		fail_at = fail_at,
		reached = fail_at > 0 && f.requests >= fail_at,
		observed = observed,
		blank = run.shown == Shown{},
		clean = run.shown.status == 200 && run.shown.capabilities == want,
	}, f.requests
}

@(test)
a_refused_allocation_observes_no_document :: proc(t: ^testing.T) {
	// Controls of the verdict: an observation despite a reached fault, and a
	// sequence without its final clean read.
	good := [3]Read_Attempt {
		{fail_at = 1, reached = true, blank = true},
		{fail_at = 2, reached = true, blank = true},
		{fail_at = 3, observed = true, clean = true},
	}
	testing.expect(t, swept(2, good[:]))
	credited := good
	credited[1] = {fail_at = 2, reached = true, observed = true, clean = true}
	testing.expect(t, !swept(2, credited[:]))
	testing.expect(t, !swept(2, good[:2]))

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	baseline, requests := read_attempt(t, &track, 0)
	testing.expect(t, baseline.observed && baseline.clean && requests > 0)
	attempts := make([dynamic]Read_Attempt, context.temp_allocator)
	for fail_at in 1 ..= requests + 1 {
		attempt, _ := read_attempt(t, &track, fail_at)
		append(&attempts, attempt)
	}
	testing.expectf(t, swept(requests, attempts[:]), "%d requests: %v", requests, attempts[:])
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// The labels of a document are compared one by one, not as one joined text.
@(test)
label_lists_differ_by_boundary_order_and_count :: proc(t: ^testing.T) {
	listed :: proc(t: ^testing.T, source: string) -> (Labels, bool) {
		value, err := json.parse_string(source, json.DEFAULT_SPECIFICATION, true)
		testing.expect_value(t, err, json.Error.None)
		defer json.destroy_value(value)
		return labels_of(value)
	}
	clean, ok := listed(t, `["workflows","workflow-editor","workers"]`)
	again, same := listed(t, `["workflows","workflow-editor","workers"]`)
	testing.expect(t, ok && same && clean == again)
	for source in ([]string{
		`["workflows,workflow-editor","workers"]`,
		`["workflow-editor","workflows","workers"]`,
		`["workflows","workflow-editor"]`,
		`["workflows","workflow-editor","workers",""]`,
	}) {
		other, fits := listed(t, source)
		testing.expectf(t, fits && clean != other, "%s", source)
	}
	_, fits := listed(t, `["a","b","c","d","e","f","g","h","i"]`)
	testing.expect(t, !fits)
}
