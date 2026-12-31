package tracker_native_test

import "core:mem"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import writer "../../../odin/connectors/wrike/writer"
import sp "../../../odin/specialist"

@(test)
tracker_unicode_and_terminal_statuses :: proc(t: ^testing.T) {
	a := context.temp_allocator
	long, err := strings.repeat("🙂", 3001, a)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	title := sp.tracker_prefix(long, sp.TRACKER_TITLE_SCALARS)
	description := sp.tracker_prefix(long, sp.TRACKER_DESCRIPTION_SCALARS)
	testing.expect_value(t, len(title), 4*200)
	testing.expect_value(t, len(description), 4*3000)
	testing.expect(t, utf8.valid_string(title) && utf8.valid_string(description))
	testing.expect_value(t, sp.tracker_lifecycle(.Completed), sp.Tracker_Lifecycle.Succeeded)
	testing.expect_value(t, sp.tracker_lifecycle(.Failed), sp.Tracker_Lifecycle.Failed)
	testing.expect_value(t, sp.tracker_lifecycle(.Cancelled), sp.Tracker_Lifecycle.Cancelled)
	testing.expect_value(t, sp.tracker_lifecycle(.Running), sp.Tracker_Lifecycle.Active)
	change := writer.Change{
		op = .Tasks_Create, target = {.Folder, "Folder"}, title = title,
		description = description, correlation = "tracker-event",
	}
	request, ok := writer.build(change, a, tracker = true)
	if testing.expect(t, ok) {
		testing.expect(t, strings.has_prefix(request.body, "title=%F0%9F%99%82"))
		testing.expect(t, strings.contains(request.body, "&description=%5Bnoko-correlation%3Atracker-event%5D%20%F0"))
	}
	_, ordinary := writer.build(change, a)
	testing.expect(t, !ordinary)
}

Fail_Allocator :: struct {
	backing: mem.Allocator,
	injected, count: int,
}

fail_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                    old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Fail_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := f.count
		f.count += 1
		if index == f.injected {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
tracker_wire_build_does_not_publish_partial_requests :: proc(t: ^testing.T) {
	change := writer.Change{
		op = .Tasks_Update, target = {.Task, "Remote"}, description = "queued → completed",
		custom_status = "ApprovedStatus", correlation = "tracker-event",
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	f := Fail_Allocator{mem.dynamic_arena_allocator(&arena), -1, 0}
	a := mem.Allocator{fail_alloc, &f}
	expected, ok := writer.build(change, a, tracker = true)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, expected.path, "/tasks/Remote")
	testing.expect_value(t, expected.body, "description=%5Bnoko-correlation%3Atracker-event%5D%20queued%20%E2%86%92%20completed&customStatus=ApprovedStatus")
	allocations := f.count
	for index in 0..<allocations {
		f.injected, f.count = index, 0
		actual, built := writer.build(change, a, tracker = true)
		testing.expect(t, !built && actual.path == "" && actual.body == "")
	}
	change.description = "[riela-correlation:foreign] copied"
	_, valid := writer.build(change, a, tracker = true)
	testing.expect(t, !valid)
}
