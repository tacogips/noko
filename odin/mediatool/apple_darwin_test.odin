#+test
#+build darwin
package mediatool

import "core:mem"
import "core:testing"

@(test)
apple_request_is_closed_and_length_delimited :: proc(t: ^testing.T) {
	scratch: [256]u8
	call, built := build_call(.Gray, {interval = 2.5, samples = 3}, &scratch)
	if !testing.expect(t, built) {return}
	req := Apple_Request{
		nonce = {0 = 1}, hashes = {{0 = 1}, {0 = 2}, {0 = 3}, {0 = 4}, {0 = 5}, {0 = 6}},
		input_size = 50029, resources = {1024, 2, 64, 90}, milliseconds = 100,
		operation = .Gray, call = call,
	}
	bytes: [APPLE_WIRE_BODY + 4]u8
	if !testing.expect(t, apple_request(&req, &bytes)) {return}
	testing.expect_value(t, apple_wire_read(bytes[:4]), u64(APPLE_WIRE_BODY))
	testing.expect_value(t, string(bytes[4:8]), "NMA1")
	testing.expect_value(t, apple_wire_read(bytes[216:224]), u64(50029))
	testing.expect_value(t, apple_wire_read(bytes[245:249]), u64(816))
	testing.expect_value(t, apple_wire_read(bytes[297:301]), u64(3))
	for mutation in 0 ..< 6 {
		bad := req
		switch mutation {
		case 0: bad.call.argv[1] = "/etc/passwd"
		case 1: bad.call.stdout_cap = 0
		case 2: bad.operation = .Probe
		case 3: bad.nonce = {}
		case 4: bad.hashes[3] = {}
		case 5: bad.milliseconds = 1 + 90000
		}
		testing.expectf(t, !apple_request(&bad, &bytes), "accepted mutated request %d", mutation)
	}
}

@(test)
apple_measurement_checks_each_guest_limit :: proc(t: ^testing.T) {
	resources := Resources{1024, 2, 64, 90}
	record: [44]u8
	copy(record[:], "NMM1")
	for number, i in ([5]u64{1073741824, 200000, 100000, 64, 64}) {
		apple_wire_number(record[4 + i * 8:][:8], number)
	}
	testing.expect(t, apple_guest_measurement(record[:], resources))
	testing.expect(t, !apple_guest_measurement(record[:43], resources))
	for i in 0 ..< 5 {
		changed := record
		changed[4 + 8 * i + 7] ~= 1
		testing.expectf(t, !apple_guest_measurement(changed[:], resources), "accepted changed limit %d", i)
	}
}

@(test)
apple_stop_evidence_requires_bound_complete_frames :: proc(t: ^testing.T) {
	req := Apple_Request{nonce = {0 = 42}, resources = {1024, 2, 64, 90}, operation = .Measure}
	for &pin, i in req.hashes {pin[0] = u8(i + 1)}
	bytes: [APPLE_EVIDENCE_SIZE]u8
	prepared := bytes[:APPLE_PREPARED_SIZE]
	exit := bytes[APPLE_PREPARED_SIZE:][:APPLE_EXIT_SIZE]
	stopped := bytes[APPLE_PREPARED_SIZE + APPLE_EXIT_SIZE:]
	apple_wire_number(prepared[:4], u64(len(prepared) - 4))
	apple_wire_number(exit[:4], u64(len(exit) - 4))
	apple_wire_number(stopped[:4], u64(len(stopped) - 4))
	prepared[4], exit[4], stopped[4] = 1, 2, 3
	copy(prepared[5:21], req.nonce[:])
	copy(exit[5:21], req.nonce[:])
	copy(stopped[5:21], req.nonce[:])
	for &pin, i in req.hashes {copy(prepared[21 + 32 * i:][:32], pin[:])}
	apple_wire_number(prepared[213:221], 1073741824)
	apple_wire_number(prepared[221:223], 2)
	apple_wire_number(prepared[223:225], 64)
	prepared[225], prepared[226] = 0x7f, u8(req.operation)
	apple_wire_number(prepared[227:235], 1073741824 + 268435456)
	apple_wire_number(prepared[235:237], 2)
	apple_wire_number(prepared[237:245], 268435456)
	apple_wire_number(prepared[245:247], 64)
	proven, ok := apple_terminal(&req, bytes[:])
	testing.expect(t, proven && ok)
	exit[len(exit) - 1] = 1
	proven, ok = apple_terminal(&req, bytes[:])
	testing.expect(t, proven && !ok)
	exit[len(exit) - 1] = 0
	for index in ([9]int{
		4, 5, 21, 224, 236, 246, APPLE_PREPARED_SIZE + 4,
		APPLE_PREPARED_SIZE + APPLE_EXIT_SIZE + 4, len(bytes) - 1,
	}) {
		bad := bytes
		bad[index] ~= 1
		mutant_proven, _ := apple_terminal(&req, bad[:])
		testing.expectf(t, !mutant_proven, "accepted mutated response byte %d", index)
	}
	truncated, _ := apple_terminal(&req, bytes[:len(bytes) - 1])
	testing.expect(t, !truncated)
}

@(private)
Apple_Allocation_Test :: struct {backing: mem.Allocator, count, fail_at: int}

@(private)
apple_failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	test := (^Apple_Allocation_Test)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := test.count
		test.count += 1
		if index == test.fail_at {return nil, .Out_Of_Memory}
	}
	return test.backing.procedure(test.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
apple_initial_observation_does_not_publish_after_allocation_failure :: proc(t: ^testing.T) {
	profile := Profile{
		{runtime = .Apple_Container, runner_path = RUNNER, image = IMAGE},
		{1024, 2, 64, 30},
	}
	policy := Apple_Policy{path = RUNNER, versions = {APPLE_LOCAL_VERSION}}
	for fail_at in 0 ..< 3 {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		test := Apple_Allocation_Test{backing = mem.dynamic_arena_allocator(&arena), fail_at = fail_at}
		admission, binding, result := apple_local_observe(
			profile, policy, "fixture", "/unreachable/.noko", {{0 = 1}, {0 = 2}, {0 = 3}, {0 = 4}},
			{}, nil, nil, false, {apple_failing_allocator, &test},
		)
		testing.expect(t, admission.identity.digest == {} && binding.identity == {})
		if apple_supported() {
			testing.expect(t, result == .Failed && test.count > fail_at)
		} else {
			testing.expect(t, result == .Refused)
		}
	}
}
