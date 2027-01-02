#+test

#+build darwin
package deliverylocal

import "base:runtime"
import "core:mem"
import "core:testing"
import dd ".."

@(private)
Release_Observe_Trace :: struct {
	ticks, stop_at: int,
}

@(private)
release_observe_test_tick :: proc(data: rawptr, _: u64, _: bool) -> dd.Error {
	trace := cast(^Release_Observe_Trace)data
	trace.ticks += 1
	return .Timeout if trace.ticks == trace.stop_at else .None
}

@(private)
Release_Observe_Allocation :: struct {
	base: mem.Allocator,
	calls, frees, fail_at: int,
	fail_free: bool,
}

@(private)
release_observe_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                      old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]u8, mem.Allocator_Error) {
	state := cast(^Release_Observe_Allocation)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		state.calls += 1
		if state.calls == state.fail_at do return nil, .Out_Of_Memory
	}
	bytes, err := state.base.procedure(state.base.data, mode, size, alignment, old_memory, old_size, loc)
	if mode == .Free {
		state.frees += 1
		if err == nil && state.fail_free do return nil, .Invalid_Pointer
	}
	return bytes, err
}

@(test)
read_release_observe_native_member_content_order :: proc(t: ^testing.T) {
	bundle := dd.Bundle{version = "1.2.3-beta.2+offline", build_number = 93}
	buffer: [4096]u8
	plist := transmute([]u8)render_plist(bundle.version, bundle.build_number, buffer[:])
	if !testing.expect(t, len(plist) > 0) do return
	for cut in 0..=2 {
		trace := Release_Observe_Trace{stop_at = cut}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		failure := release_member_content_checked(.Plist, plist, &bundle, &io)
		testing.expect(t, failure == (Read_IO_Failure{} if cut == 0 else {primary = .Timeout}))
		testing.expect_value(t, trace.ticks, 2 if cut == 0 else cut)
	}
	for kind in ([?]dd.Member_Kind{.Plist, .Icon}) {
		trace := Release_Observe_Trace{stop_at = 2}
		progress := read_progress_begin({&trace, release_observe_test_tick})
		io := Read_IO_Check{progress = &progress}
		expected := dd.Error.Metadata if kind == .Plist else .Icon
		bad := [?]u8{0}
		testing.expect(t, release_member_content_checked(kind, bad[:], &bundle, &io) == {primary = expected})
		testing.expect_value(t, trace.ticks, 1)
	}
}
