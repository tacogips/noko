#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"

Stage_Observation :: struct {
	cancel_at, fail_at, attempts: int,
	backing: mem.Allocator,
	deny: bool,
}

observed_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	o := (^Stage_Observation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		o.attempts += 1
		if o.attempts == o.fail_at do return nil, .Out_Of_Memory
	}
	return o.backing.procedure(o.backing.data, mode, size, alignment, old, old_size, loc)
}

observe_stage :: proc(w: ^local.Workspace, pin: dd.Build_Pin, metadata: dd.Metadata, gate: ^Gate, o: ^Stage_Observation) -> (dd.Bundle_Pin, dd.Outcome) {
	open_before := fixture_descriptors()
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	o.backing = mem.tracking_allocator(&tracker)
	defer o.backing = {}
	staged, outcome := observe_stage_allocated(w, pin, metadata, {observed_allocator, o})
	// stdout is reserved for machine-readable diagnostics in this fixture verb.
	print_hex(outcome.transaction[:])
	remaining := "Unexpected"
	if outcome.remaining == {} do remaining = "None"
	if outcome.remaining == {.Candidate} do remaining = "Candidate"
	fmt.printfln(" %s %d %d %d %d %v %v %v", remaining, gate.calls, gate.cancellation_checks,
		o.attempts, len(tracker.allocation_map), open_before == fixture_descriptors(),
		staged == {}, outcome.state == {})
	return staged, outcome
}

observe_stage_allocated :: proc(w: ^local.Workspace, pin: dd.Build_Pin, metadata: dd.Metadata, allocator: mem.Allocator) -> (dd.Bundle_Pin, dd.Outcome) {
	context.allocator = allocator
	return local.stage(w, pin, metadata)
}

fixture_descriptors :: proc() -> (set: [1024]bool) {
	for i in 0 ..< len(set) do set[i] = posix.fcntl(posix.FD(i), .GETFD) >= 0
	return
}

stage_observation_case :: proc(w: ^local.Workspace, id: dd.Root_ID, arguments: []string, granted, deny: bool) -> int {
	if len(arguments) != 7 do return 2
	cancel_at, cancel_valid := strconv.parse_int(arguments[5])
	fail_at, fail_valid := strconv.parse_int(arguments[6])
	if !cancel_valid || !fail_valid || cancel_at < 0 || fail_at < 0 do return 2
	fd, store_id, opened := open_dir(arguments[4])
	if !opened do return 2
	store, err := local.workspace_open(fd, store_id)
	closed := posix.close(fd)
	if err != .None || closed != .OK {
		_ = local.workspace_close(&store)
		return 2
	}
	// lifetime: close the borrowing workspace before closing this local store.
	if local.workspace_bind_stage_metadata(w, cast(^local.Workspace)rawptr(&store)) != .None {
		_ = local.workspace_close(&store)
		return 2
	}
	observation := Stage_Observation{cancel_at = cancel_at, fail_at = fail_at, deny = deny}
	code := stage_case(w, id, arguments[:4], granted, &observation)
	workspace_closed := local.workspace_close(w)
	store_closed := local.workspace_close(&store)
	if workspace_closed != .None || store_closed != .None do return 2
	return code
}
