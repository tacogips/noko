#+test
package topicjobs_store

import "core:mem"
import "core:mem/virtual"
import "core:testing"
import jobs ".."
import wb "../../workboard"

@(private)
Reject_Allocation :: struct {
	backing: mem.Allocator,
	count, at: int,
}

@(private)
reject_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                          old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	s := (^Reject_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		at := s.count
		s.count += 1
		if at == s.at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private)
codec_fixture :: proc(t: ^testing.T, image: ^jobs.Image) -> Header {
	topic, made := wb.topic_make("topic:alpha")
	testing.expect(t, made)
	subject := jobs.Subject{1, 2, 3, topic, .Upkeep}
	live := jobs.Authority{subject = subject, active = true, policy = 1}
	bound := jobs.binding_add(image, live, {
		owner = "local", name = "fixture", task = "inspect", workflow = "job",
		id = "0123456789abcdef0123456789abcdef", revision = 1, policy = .Queue, cap = 1, step_minutes = 1,
	}, {})
	testing.expect_value(t, bound.failure, jobs.Failure.None)
	live.generation = 1
	queued := jobs.admit(image, live, {
		subject = subject, second = 1, fired_at = 1, payload = "{}",
		inputs = "{}",
		pins = {policy = 1, generation = 1, schedule = 1, input_digest = wb.sha256({123, 125})},
	})
	testing.expect_value(t, queued.failure, jobs.Failure.None)
	return {version = VERSION, owner = {1, 2}, directory = {1, 4}, lock = {1, 5}}
}

@(test)
codec_refuses_allocation_failures :: proc(t: ^testing.T) {
	source, source_error := new(jobs.Image)
	target, target_error := new(jobs.Image)
	defer free(source)
	defer free(target)
	if !testing.expect(t, source_error == nil && target_error == nil) {return}
	header := codec_fixture(t, source)
	good: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&good) == nil) {return}
	defer virtual.arena_destroy(&good)
	allocator := virtual.arena_allocator(&good)
	valid, why := encode(source, header, allocator)
	if !testing.expect_value(t, why, jobs.Failure.None) {return}
	for decoding in ([]bool{false, true}) {
		succeeded := false
		for at in 0..<512 {
			trial: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&trial) == nil) {return}
			defer virtual.arena_destroy(&trial)
			guard := Reject_Allocation{virtual.arena_allocator(&trial), 0, at}
			a := mem.Allocator{reject_allocation, &guard}
			fault: jobs.Failure
			if decoding {
				target.last_id = 0
				fault = decode(valid[:], target, header, a)
				if fault != .None {
					testing.expect_value(t, target.last_id, u64(0))
				} else {
					testing.expect_value(t, target.last_id, source.last_id)
				}
			} else {
				encoded: [dynamic]u8
				encoded, fault = encode(source, header, a)
				if fault != .None {testing.expect(t, len(encoded) == 0)}
			}
			if fault == .None {
				succeeded = true
				break
			}
		}
		testing.expect(t, succeeded)
	}
}

@(test)
codec_rejects_scoped_image_changes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	source, one := new(jobs.Image, a)
	target, two := new(jobs.Image, a)
	if !testing.expect(t, one == nil && two == nil) {return}
	header := codec_fixture(t, source)
	buf, status := encode(source, header, a)
	if !testing.expect_value(t, status, jobs.Failure.None) {return}
	testing.expect_value(t, decode(buf[:], target, header, a), jobs.Failure.None)
	header.lock.inode += 1
	testing.expect_value(t, decode(buf[:], target, header, a), jobs.Failure.Corrupt)
	header.lock.inode -= 1
	buf[len(buf)/2] ~= 1
	testing.expect_value(t, decode(buf[:], target, header, a), jobs.Failure.Corrupt)
	testing.expect_value(t, decode(buf[:len(buf)-1], target, header, a), jobs.Failure.Corrupt)
}
