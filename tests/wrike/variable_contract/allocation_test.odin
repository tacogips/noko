package wrike_variable_contract

import "core:mem"
import "core:testing"
import reader "../../../odin/connectors/wrike/reader"
import req "../../../odin/connectors/wrike/reader/request"
import wire "../../../odin/connectors/wrike/wire"

Direct_Allocator :: struct {
	backing: mem.Allocator,
	fail_at, attempts, resizes: int,
	refused: bool,
}

direct_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Direct_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if mode == .Resize || mode == .Resize_Non_Zeroed do a.resizes += 1
		attempt := a.attempts
		a.attempts += 1
		if attempt == a.fail_at {
			a.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return a.backing.procedure(a.backing.data, mode, size, alignment, old, old_size, loc)
}

Direct_Attempts :: struct {
	attempts, resizes: int,
	refused, empty_pair: bool,
}

direct_attempt :: proc(t: ^testing.T, request: req.Request, fields, literal: string, fail_at: int) -> Direct_Attempts {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	backing := mem.tracking_allocator(&tracking)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer {
		mem.dynamic_arena_destroy(&arena)
		testing.expectf(t, len(tracking.allocation_map) == 0, "%v allocation %d: arena backing leaked",
			request.op, fail_at)
	}
	fault := Direct_Allocator{backing = mem.dynamic_arena_allocator(&arena), fail_at = fail_at}
	document, variables, built := reader.direct(request, fields, {direct_allocator_proc, &fault})
	if fail_at < 0 {
		testing.expectf(t, built && variables == literal && document != "", "%v: unfaulted control failed", request.op)
	} else {
		testing.expectf(t, fault.refused && !built, "%v allocation %d: expected a reached fault and false success bit",
			request.op, fail_at)
	}
	// The empty pair distinguishes early returns here. Failed bytes are never sent downstream.
	return {fault.attempts, fault.resizes, fault.refused, document == "" && variables == ""}
}

sweep_direct :: proc(t: ^testing.T, request: req.Request, fields, literal: string) -> int {
	baseline := direct_attempt(t, request, fields, literal, -1)
	if !testing.expectf(t, baseline.attempts > 2, "%v: expected document, buffer and scalar allocations", request.op) {
		return 0
	}
	early_scalar_failures := 0
	for at in 0..<baseline.attempts {
		observed := direct_attempt(t, request, fields, literal, at)
		if at == 0 {
			testing.expect(t, observed.empty_pair)
		} else if observed.refused && observed.empty_pair {
			early_scalar_failures += 1
		}
	}
	expected := 0
	if request.page_size > 0 do expected = 1
	testing.expectf(t, early_scalar_failures == expected,
		"%v: expected %d immediate scalar failures after document allocation, got %d",
		request.op, expected, early_scalar_failures)
	return baseline.resizes
}

@(test)
saved_direct_allocation_and_resize_failures :: proc(t: ^testing.T) {
	resizes := 0
	for row in images() {
		request, fields, ok := saved_request(t, row.view, row.request)
		if ok do resizes += sweep_direct(t, request, fields, row.literal)
	}
	testing.expect(t, resizes > 0)
}

@(test)
direct_failed_string_observation :: proc(t: ^testing.T) {
	path := "/a"
	request, fields, ok := saved_request(t, download_view(path, path),
		{op = .Attachments_Download, target = {.Attachment, "A"}, destination = path})
	if !ok do return

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	// Zero-based: concatenate is 0, opening brace is 1, and the first
	// allocation of the ID scalar is 2. Destination marshaling still occurs.
	for at in 1..=2 {
		fault := Direct_Allocator{backing = mem.dynamic_arena_allocator(&arena), fail_at = at}
		document, variables, built := reader.direct(request, fields, {direct_allocator_proc, &fault})
		testing.expectf(t, fault.refused && !built && document != "", "fault %d: expected a refused partial result", at)
		testing.expectf(t, fault.attempts == 4, "fault %d: both scalar allocations must be attempted", at)
		expected_prefix := "{" if at == 2 else ""
		testing.expect_value(t, variables, expected_prefix)
	}
}

@(test)
wire_cap_and_sticky_failure :: proc(t: ^testing.T) {
	byte_cap :: 16_777_216
	for fits in ([?]bool{true, false}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		allocator := mem.dynamic_arena_allocator(&arena)
		data, err := make([dynamic]u8, byte_cap - 2, byte_cap, allocator)
		if !testing.expect(t, err == nil) do return
		buffer := wire.Buffer{data = data}
		data = nil
		if fits {
			wire.put(&buffer, "A", "B")
			testing.expect(t, !buffer.failed)
			testing.expect_value(t, len(buffer.data), byte_cap)
			testing.expect_value(t, string(buffer.data[byte_cap-2:]), "AB")
			wire.put(&buffer, "C")
			testing.expect(t, buffer.failed)
			testing.expect_value(t, len(buffer.data), byte_cap)
		} else {
			wire.put(&buffer, "A", "BC")
			testing.expect(t, buffer.failed)
			testing.expect_value(t, len(buffer.data), byte_cap - 1)
			testing.expect_value(t, string(buffer.data[byte_cap-2:]), "A")
			// One byte still fits. A sticky buffer must leave it unused.
			wire.put(&buffer, "D")
			testing.expect(t, buffer.failed)
			testing.expect_value(t, len(buffer.data), byte_cap - 1)
			testing.expect_value(t, string(buffer.data[byte_cap-2:]), "A")
		}
	}
}
