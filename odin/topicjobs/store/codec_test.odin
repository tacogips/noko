#+test
package topicjobs_store

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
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
	codec_capacity(t)
}

@(private = "file")
CAPACITY_PREFIX :: 1637
@(private = "file")
CAPACITY_ENTRIES :: 5 * CAPACITY_PREFIX
@(private = "file")
CAPACITY_LAST :: u64(6 * CAPACITY_PREFIX)
@(private = "file")
BOUNDARY_RECEIPT :: "boundary-receipt"

@(private = "file")
Capacity_Fixture :: struct {
	prefix: ^jobs.Image,
	header: Header,
	a, b: jobs.Authority,
}

@(private = "file")
capacity_item :: proc(live: jobs.Authority, request: u64, second: i64 = 1) -> jobs.Occurrence {
	item := jobs.Occurrence{
		subject = live.subject, second = second, fired_at = second, payload = "{}", inputs = "{}",
		pins = {policy = live.policy, generation = live.generation, schedule = 1,
		        input_digest = wb.sha256({123, 125})},
	}
	if request != 0 {item.manual = {action = .Run, id = request, base = 1}}
	return item
}

@(private = "file")
capacity_complete :: proc(t: ^testing.T, image: ^jobs.Image, live: jobs.Authority, id: u64,
                          receipt: string, run: u64) -> bool {
	attempt := image.last_id + 1
	return testing.expect_value(t, jobs.claim(image, live, id), jobs.Result{.None, attempt, true}) &&
	       testing.expect_value(t, jobs.offer_mark(image, live.subject, id, attempt, true), jobs.Result{.None, id, true}) &&
	       testing.expect_value(t, jobs.dispatched(image, live.subject, id, attempt, receipt, run), jobs.Result{.None, id, true}) &&
	       testing.expect_value(t, jobs.finish(image, live.subject, id, attempt, receipt, run, .Succeeded),
	                            jobs.Result{.None, id, true})
}

// Copies inline rows. All row strings borrow from the source fixture's arena
// (or literals), which outlives the destination.
@(private = "file")
capacity_copy :: proc(dest, source: ^jobs.Image) {
	dest.binding_count, dest.occurrence_count, dest.entry_count =
		source.binding_count, source.occurrence_count, source.entry_count
	dest.last_id = source.last_id
	copy(dest.bindings[:dest.binding_count], source.bindings[:source.binding_count])
	copy(dest.occurrences[:dest.occurrence_count], source.occurrences[:source.occurrence_count])
	copy(dest.entries[:dest.entry_count], source.entries[:source.entry_count])
}

// The caller owns the arena and the bytes returned from it.
@(private = "file")
capacity_snapshot :: proc(t: ^testing.T, image: ^jobs.Image, header: Header, a: mem.Allocator) -> ([]u8, bool) {
	encoded, why := encode(image, header, a)
	if !testing.expect_value(t, why, jobs.Failure.None) {return nil, false}
	if !testing.expect(t, len(encoded) <= MAX_IMAGE) {return nil, false}
	return encoded[:], true
}

@(private = "file")
capacity_stable :: proc(t: ^testing.T, image: ^jobs.Image, header: Header, before: []u8) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	after, ok := capacity_snapshot(t, image, header, virtual.arena_allocator(&arena))
	if !ok {return}
	testing.expect(t, bytes.equal(before, after), "complete v1 image changed after an unchanged decision")
}

@(private = "file")
capacity_seed :: proc(t: ^testing.T, image: ^jobs.Image, a: mem.Allocator) -> (Capacity_Fixture, bool) {
	header := codec_fixture(t, image)
	live := jobs.Authority{subject = image.bindings[0].subject, policy = 1, generation = 1, active = true}
	topic, made := wb.topic_make("topic:beta")
	if !testing.expect(t, made) {return {}, false}
	other := live
	other.subject.topic, other.generation = topic, 0
	record := image.bindings[0].record
	record.id = "abcdef0123456789abcdef0123456789"
	if !testing.expect_value(t, jobs.binding_add(image, other, record, {}), jobs.Result{.None, 1, true}) {
		return {}, false
	}
	other.generation = 1
	// The fixed receipt buffers belong to the prefix arena through the last branch.
	receipts, err := make([][24]u8, CAPACITY_PREFIX, a)
	if !testing.expect(t, err == nil) {return {}, false}
	for i in 0..<CAPACITY_PREFIX {
		id := u64(1)
		if i != 0 {
			id = image.last_id + 1
			if !testing.expect_value(t, jobs.admit(image, live, capacity_item(live, u64(i))),
			                         jobs.Result{.None, id, true}) {return {}, false}
		}
		receipt := fmt.bprintf(receipts[i][:], "prefix-%d", i)
		if !capacity_complete(t, image, live, id, receipt, u64(i + 1)) {return {}, false}
	}
	ok := testing.expect(t, image.entry_count == CAPACITY_ENTRIES && image.occurrence_count == CAPACITY_PREFIX &&
	                     image.last_id == CAPACITY_LAST, "completed prefix must have 8185 entries and ID 9822")
	return {image, header, live, other}, ok
}

@(private = "file")
capacity_skip :: proc(t: ^testing.T, image: ^jobs.Image, live: jobs.Authority, second: i64,
                      outcome: jobs.Outcome) -> bool {
	id := image.last_id + 1
	return testing.expect_value(t, jobs.admit(image, live, capacity_item(live, 0, second), outcome),
	                            jobs.Result{.None, id, true})
}

@(private = "file")
capacity_admission_witness :: proc(t: ^testing.T, f: Capacity_Fixture, entries: int) -> int {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return 0}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, a)
	if !testing.expect(t, err == nil) {return 0}
	capacity_copy(image, f.prefix)
	id := image.last_id + 1
	switch entries {
	case 8190:
		if !testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 2000)), jobs.Result{.None, id, true}) ||
		   !capacity_complete(t, image, f.a, id, BOUNDARY_RECEIPT, 2000) {return 0}
	case 8189:
		if !capacity_skip(t, image, f.a, 61, .Collapsed) || !capacity_skip(t, image, f.a, 121, .Collapsed) {return 0}
	case 8188:
		if !testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 2000)), jobs.Result{.None, id, true}) ||
		   !testing.expect_value(t, jobs.fence_queued(image, f.a.subject, id), jobs.Result{.None, id, true}) {return 0}
	}
	if !testing.expect_value(t, image.entry_count, entries) {return 0}
	before, ok := capacity_snapshot(t, image, f.header, a)
	if !ok {return 0}
	if !testing.expect_value(t, decode(before, image, f.header, a), jobs.Failure.None) {return 0}
	result := jobs.admit(image, f.a, capacity_item(f.a, 2001))
	refused := testing.expect_value(t, result, jobs.Result{.Exhausted, 0, false})
	capacity_stable(t, image, f.header, before)
	if refused && entries == 8190 {
		if capacity_skip(t, image, f.b, 61, .Overlap) {
			testing.expect_value(t, image.entry_count, jobs.MAX_RECORDS)
		}
	}
	return 1 if refused else 0
}

@(private = "file")
capacity_exact_fit :: proc(t: ^testing.T, f: Capacity_Fixture, held: jobs.Stage) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, a)
	if !testing.expect(t, err == nil) {return}
	capacity_copy(image, f.prefix)
	skip_first := held == .Invalid
	if skip_first && !capacity_skip(t, image, f.b, 61, .Collapsed) {return}
	item := capacity_item(f.a, 2000)
	id := image.last_id + 1
	if !testing.expect_value(t, jobs.admit(image, f.a, item), jobs.Result{.None, id, true}) {return}
	if !skip_first {
		if !testing.expect_value(t, jobs.admit(image, f.b, capacity_item(f.b, 2000)),
		                         jobs.Result{.Exhausted, 0, false}) {return}
	}
	attempt: u64
	if held == .Claimed || held == .Dispatched {
		attempt = image.last_id + 1
		if !testing.expect_value(t, jobs.claim(image, f.a, id), jobs.Result{.None, attempt, true}) {return}
	}
	if held == .Dispatched {
		if !testing.expect_value(t, jobs.offer_mark(image, f.a.subject, id, attempt, true), jobs.Result{.None, id, true}) ||
		   !testing.expect_value(t, jobs.dispatched(image, f.a.subject, id, attempt, BOUNDARY_RECEIPT, 2000),
		                         jobs.Result{.None, id, true}) {return}
	}
	if !skip_first && !capacity_skip(t, image, f.b, 61, .Collapsed) {return}
	before, ok := capacity_snapshot(t, image, f.header, a)
	if !ok {return}
	if !testing.expect_value(t, decode(before, image, f.header, a), jobs.Failure.None) {return}
	testing.expect_value(t, jobs.admit(image, f.b, capacity_item(f.b, 0, 121), .Overlap), jobs.Result{.Exhausted, 0, false})
	capacity_stable(t, image, f.header, before)

	if attempt == 0 {
		attempt = image.last_id + 1
		if !testing.expect_value(t, jobs.claim(image, f.a, id), jobs.Result{.None, attempt, true}) {return}
	}
	if held != .Dispatched {
		for opening in ([]bool{true, false, true}) {
			if !testing.expect_value(t, jobs.offer_mark(image, f.a.subject, id, attempt, opening),
			                         jobs.Result{.None, id, true}) {return}
		}
		if !testing.expect_value(t, jobs.dispatched(image, f.a.subject, id, attempt, BOUNDARY_RECEIPT, 2000),
		                         jobs.Result{.None, id, true}) {return}
	}
	if !testing.expect_value(t, jobs.finish(image, f.a.subject, id, attempt, BOUNDARY_RECEIPT, 2000, .Succeeded),
	                         jobs.Result{.None, id, true}) {return}
	if !testing.expect_value(t, image.entry_count, jobs.MAX_RECORDS) {return}
	full, encoded := capacity_snapshot(t, image, f.header, a)
	if !encoded {return}
	if !testing.expect_value(t, decode(full, image, f.header, a), jobs.Failure.None) {return}
	testing.expect_value(t, image.last_id, CAPACITY_LAST + 9)
	testing.expect_value(t, image.occurrence_count, CAPACITY_PREFIX + 2)
	testing.expect_value(t, jobs.admit(image, f.a, item), jobs.Result{.None, id, false})
	conflict := item
	conflict.manual.base = 2
	testing.expect_value(t, jobs.admit(image, f.a, conflict), jobs.Result{.Conflict, 0, false})
	denied := f.a
	denied.generation += 1
	testing.expect_value(t, jobs.admit(image, denied, item), jobs.Result{.Denied, 0, false})
	testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 2001)), jobs.Result{.Exhausted, 0, false})
	capacity_history(t, image, f.b)
	capacity_stable(t, image, f.header, full)
}

@(private = "file")
capacity_history :: proc(t: ^testing.T, image: ^jobs.Image, live: jobs.Authority) {
	first, why := jobs.page(image, live, .History, {}, 1)
	if !testing.expect(t, why == .None && first.count == 1 && first.next != {}) {return}
	next, next_why := jobs.page(image, live, .History, first.next, 1)
	if !testing.expect(t, next_why == .None && next.count == 1 && next.next == {}) {return}
	due, skipped := image.entries[first.indices[0]], image.entries[next.indices[0]]
	testing.expect(t, due.sequence < skipped.sequence && due.stage == .Due &&
	               skipped.stage == .Skipped && skipped.outcome == .Collapsed &&
	               due.occurrence == skipped.occurrence, "ordered scoped automatic skip history")
	testing.expect_value(t, jobs.admit(image, live, capacity_item(live, 0, 61), .Collapsed),
	                     jobs.Result{.None, skipped.occurrence, false})
}

@(private = "file")
capacity_fence :: proc(t: ^testing.T, f: Capacity_Fixture, change_grant: bool) {
	image, err := new(jobs.Image)
	if !testing.expect(t, err == nil) {return}
	defer free(image)
	capacity_copy(image, f.prefix)
	// Branch at the preceding completed lifecycle (8180 entries).
	image.entry_count -= 5
	image.occurrence_count -= 1
	image.last_id -= 6
	ids: [2]u64
	for &id, i in ids {
		id = image.last_id + 1
		if !testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, u64(2000 + i))),
		                         jobs.Result{.None, id, true}) {return}
	}
	if change_grant {
		cmd := jobs.Request{action = .Rebind, id = 1, base = 1}
		testing.expect_value(t, jobs.grant_update(image, f.a, cmd), jobs.Result{.None, 2, true})
		testing.expect_value(t, jobs.grant_update(image, f.a, cmd), jobs.Result{.None, 2, false})
	} else {
		row := jobs.binding(image, f.a.subject)
		if !testing.expect(t, row != nil) {return}
		paused := f.a
		paused.active = false
		testing.expect_value(t, jobs.fence(image, row, paused), jobs.Result{.None, 0, true})
		testing.expect_value(t, jobs.fence(image, row, paused), jobs.Result{.None, 0, false})
	}
	if !testing.expect_value(t, image.entry_count, 8186) {return}
	for id in ids {
		item := jobs.occurrence(image, f.a.subject, id)
		if !testing.expect(t, item != nil) {return}
		testing.expect(t, item.stage == .Skipped && item.outcome == .Stale && item.attempt == 0)
		resumed := f.a
		if change_grant {resumed.generation = 2}
		testing.expect_value(t, jobs.claim(image, resumed, id), jobs.Result{.Conflict, 0, false})
	}
}

@(private = "file")
Capacity_Legacy :: struct {
	stage: jobs.Stage,
	free_slots: int,
	padding: int,
	offered, competing, refuse: bool,
}

// Build a short history with the public decisions in a low-occupancy image.
// Join it to the completed prefix by rebasing all journal IDs, then require
// an ordinary v1 encode/decode before trying any decisions on the result.
@(private = "file")
capacity_legacy_tail :: proc(t: ^testing.T, image: ^jobs.Image, f: Capacity_Fixture,
                             spec: Capacity_Legacy) -> (id, attempt: u64, ok: bool) {
	tail, err := new(jobs.Image)
	if !testing.expect(t, err == nil) {return 0, 0, false}
	defer free(tail)
	tail.binding_count = image.binding_count
	copy(tail.bindings[:tail.binding_count], image.bindings[:image.binding_count])
	if spec.padding == 3 || spec.padding == 5 {
		if !testing.expect_value(t, jobs.admit(tail, f.b, capacity_item(f.b, 1999)), jobs.Result{.None, 1, true}) ||
		   !testing.expect_value(t, jobs.fence_queued(tail, f.b.subject, 1), jobs.Result{.None, 1, true}) {
			return 0, 0, false
		}
	}
	if spec.padding == 2 || spec.padding == 4 || spec.padding == 5 {
		if !capacity_skip(t, tail, f.b, 61, .Collapsed) {return 0, 0, false}
	}
	if spec.padding == 4 && !capacity_skip(t, tail, f.b, 121, .Overlap) {return 0, 0, false}
	id = tail.last_id + 1
	if !testing.expect_value(t, jobs.admit(tail, f.a, capacity_item(f.a, 2000)), jobs.Result{.None, id, true}) {
		return 0, 0, false
	}
	if spec.stage != .Queued {
		attempt = tail.last_id + 1
		if !testing.expect_value(t, jobs.claim(tail, f.a, id), jobs.Result{.None, attempt, true}) {return 0, 0, false}
		if spec.offered && !testing.expect_value(t, jobs.offer_mark(tail, f.a.subject, id, attempt, true),
		                                         jobs.Result{.None, id, true}) {return 0, 0, false}
		if spec.stage == .Dispatched &&
		   !testing.expect_value(t, jobs.dispatched(tail, f.a.subject, id, attempt, BOUNDARY_RECEIPT, 2000),
		                         jobs.Result{.None, id, true}) {return 0, 0, false}
	}
	if spec.competing {
		owner := f.a if spec.stage == .Queued else f.b
		other_id := tail.last_id + 1
		if !testing.expect_value(t, jobs.admit(tail, owner, capacity_item(owner, 2001)), jobs.Result{.None, other_id, true}) {
			return 0, 0, false
		}
	}
	if !testing.expect(t, tail.entry_count <= jobs.MAX_RECORDS - image.entry_count &&
	                   image.entry_count + tail.entry_count == jobs.MAX_RECORDS - spec.free_slots &&
	                   tail.occurrence_count <= jobs.MAX_OCCURRENCES - image.occurrence_count &&
	                   tail.last_id <= max(u64) - image.last_id) {return 0, 0, false}

	offset := image.last_id
	for o in tail.occurrences[:tail.occurrence_count] {
		row := o
		row.id += offset
		if row.attempt != 0 {row.attempt += offset}
		image.occurrences[image.occurrence_count] = row
		image.occurrence_count += 1
	}
	for e in tail.entries[:tail.entry_count] {
		row := e
		row.sequence += offset
		row.occurrence += offset
		if row.attempt != 0 {row.attempt += offset}
		image.entries[image.entry_count] = row
		image.entry_count += 1
	}
	for &b, i in image.bindings[:image.binding_count] {
		b.watermark = tail.bindings[i].watermark
	}
	image.last_id += tail.last_id
	if attempt != 0 {attempt += offset}
	return id + offset, attempt, true
}

@(private = "file")
capacity_legacy :: proc(t: ^testing.T, f: Capacity_Fixture, spec: Capacity_Legacy) -> int {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return 0}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, a)
	if !testing.expect(t, err == nil) {return 0}
	capacity_copy(image, f.prefix)
	id, attempt, ok := capacity_legacy_tail(t, image, f, spec)
	if !ok {return 0}
	before, encoded := capacity_snapshot(t, image, f.header, a)
	if !encoded || !testing.expect_value(t, decode(before, image, f.header, a), jobs.Failure.None) {return 0}
	row := jobs.occurrence(image, f.a.subject, id)
	if !testing.expect(t, row != nil) {return 0}
	if !testing.expect(t, row.stage == spec.stage && row.attempt == attempt && row.offer_started == spec.offered) {
		return 0
	}

	refused := 0
	exhausted := jobs.Result{.Exhausted, 0, false}
	subject := f.a.subject
	testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 2000)), jobs.Result{.None, id, false})
	#partial switch spec.stage {
	case .Queued:
		if testing.expect_value(t, jobs.claim(image, f.a, id), exhausted) {refused += 1}
		if spec.free_slots == 0 {
			testing.expect_value(t, jobs.fence_queued(image, subject, id), exhausted)
		}
		if spec.competing {
			paused := f.a
			paused.active = false
			binding := jobs.binding(image, subject)
			if !testing.expect(t, binding != nil) {return refused}
			testing.expect_value(t, jobs.fence(image, binding, paused), exhausted)
			testing.expect_value(t, jobs.grant_update(image, f.a, {action = .Rebind, id = 1, base = 1}), exhausted)
		}
		capacity_stable(t, image, f.header, before)
	case .Claimed:
		if !spec.offered {
			open := jobs.offer_mark(image, subject, id, attempt, true)
			if testing.expect_value(t, open, exhausted) {refused += 1}
			capacity_stable(t, image, f.header, before)
			if open != exhausted {return refused}
			if spec.free_slots == 1 {
				testing.expect_value(t, jobs.fence_unoffered(image, subject, id, attempt), jobs.Result{.None, id, true})
				testing.expect(t, row.stage == .Skipped && row.outcome == .Stale && row.attempt == attempt)
			}
			if spec.free_slots == 2 {
				// Even an immediate skip cannot consume another subject's recovery rows.
				testing.expect_value(t, jobs.admit(image, f.b, capacity_item(f.b, 0, 181), .Overlap), exhausted)
				capacity_stable(t, image, f.header, before)
			}
			return refused
		}
		testing.expect_value(t, jobs.offer_mark(image, subject, id, attempt, true), jobs.Result{.Conflict, 0, false})
		testing.expect_value(t, jobs.fence_unoffered(image, subject, id, attempt), jobs.Result{.Conflict, 0, false})
		capacity_stable(t, image, f.header, before)
		if spec.refuse {
			testing.expect_value(t, jobs.refuse_offer(image, subject, id, attempt), jobs.Result{.None, id, true})
			testing.expect(t, row.stage == .Skipped && row.outcome == .Refused && row.attempt == attempt)
		} else if spec.free_slots == 0 {
			testing.expect_value(t, jobs.dispatched(image, subject, id, attempt, BOUNDARY_RECEIPT, 2000), exhausted)
			capacity_stable(t, image, f.header, before)
			testing.expect_value(t, jobs.offer_mark(image, subject, id, attempt, false), jobs.Result{.None, id, true})
			testing.expect_value(t, jobs.offer_mark(image, subject, id, attempt, true), exhausted)
			testing.expect(t, !row.offer_started)
		} else {
			testing.expect_value(t, jobs.dispatched(image, subject, id, attempt, BOUNDARY_RECEIPT, 2000),
			                     jobs.Result{.None, id, true})
			dispatched, saved := capacity_snapshot(t, image, f.header, a)
			if !saved {return refused}
			if spec.free_slots == 1 {
				testing.expect_value(t, jobs.finish(image, subject, id, attempt, BOUNDARY_RECEIPT, 2000, .Succeeded), exhausted)
				capacity_stable(t, image, f.header, dispatched)
			} else {
				testing.expect_value(t, jobs.finish(image, subject, id, attempt, BOUNDARY_RECEIPT, 2000, .Succeeded),
				                     jobs.Result{.None, id, true})
				testing.expect(t, row.stage == .Finished && row.outcome == .Succeeded)
			}
		}
	case .Dispatched:
		testing.expect_value(t, jobs.finish(image, subject, id, attempt, BOUNDARY_RECEIPT, 2001, .Succeeded),
		                     jobs.Result{.Conflict, 0, false})
		capacity_stable(t, image, f.header, before)
		result := jobs.finish(image, subject, id, attempt, BOUNDARY_RECEIPT, 2000, .Succeeded)
		if spec.free_slots == 0 {
			testing.expect_value(t, result, exhausted)
			capacity_stable(t, image, f.header, before)
		} else {
			testing.expect_value(t, result, jobs.Result{.None, id, true})
			testing.expect(t, row.stage == .Finished && row.outcome == .Succeeded)
		}
	case:
		testing.expect(t, false, "invalid legacy fixture stage")
	}
	return refused
}

@(private = "file")
capacity_other_limits :: proc(t: ^testing.T, f: Capacity_Fixture) {
	image, err := new(jobs.Image)
	if !testing.expect(t, err == nil) {return}
	defer free(image)
	image.binding_count = 1
	image.bindings[0] = f.prefix.bindings[0]
	for i in 0..<jobs.MANUAL_CAP {
		id := image.last_id + 1
		if !testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, u64(i + 1))),
		                         jobs.Result{.None, id, true}) {return}
	}
	testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, jobs.MANUAL_CAP + 1)),
	                     jobs.Result{.Busy, 0, false})
	testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 1)), jobs.Result{.None, 1, false})
	for i in jobs.MANUAL_CAP..<jobs.MAX_OCCURRENCES {
		if !capacity_skip(t, image, f.a, i64(i + 1), .Overlap) {return}
	}
	testing.expect_value(t, jobs.admit(image, f.a, capacity_item(f.a, 0, jobs.MAX_OCCURRENCES + 1), .Overlap),
	                     jobs.Result{.Exhausted, 0, false})
	testing.expect_value(t, image.occurrence_count, jobs.MAX_OCCURRENCES)
	testing.expect_value(t, image.entry_count, 2 * jobs.MAX_OCCURRENCES)
}

when ODIN_OS == .Darwin {
	@(private = "file")
	Capacity_Transaction :: struct {
		t: ^testing.T,
		f: Capacity_Fixture,
		id, attempt: u64,
		digest: [32]u8,
		reconcile, staged: bool,
	}

	@(private = "file")
	capacity_recheck :: proc(_: rawptr) -> bool {return true}

	@(private = "file")
	capacity_tx_seed :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
		run := (^Capacity_Transaction)(data)
		f := run.f
		capacity_copy(image, f.prefix)
		for &b in image.bindings[:image.binding_count] {
			b.subject.device, b.subject.inode = f.header.owner.device, f.header.owner.inode
		}
		for &o in image.occurrences[:image.occurrence_count] {
			o.subject.device, o.subject.inode = f.header.owner.device, f.header.owner.inode
		}
		for &e in image.entries[:image.entry_count] {
			e.subject.device, e.subject.inode = f.header.owner.device, f.header.owner.inode
		}
		if run.reconcile {
			id, attempt, ok := capacity_legacy_tail(run.t, image, f, {.Claimed, 1, 3, true, false, false})
			if !ok {return {.Internal, 0, false}}
			run.id, run.attempt = id, attempt
		}
		return {.None, 0, true}
	}

	@(private = "file")
	capacity_tx_read :: proc(image: ^jobs.Image, a: mem.Allocator, data: rawptr) -> jobs.Result {
		run := (^Capacity_Transaction)(data)
		encoded, why := encode(image, run.f.header, a)
		if why != .None {return {why, 0, false}}
		run.digest = wb.sha256(encoded[:])
		return {.None, 0, false}
	}

	@(private = "file")
	capacity_tx_apply :: proc(image: ^jobs.Image, _: mem.Allocator, data: rawptr) -> jobs.Result {
		run := (^Capacity_Transaction)(data)
		if run.reconcile {
			subject := run.f.a.subject
			dispatched := jobs.dispatched(image, subject, run.id, run.attempt, BOUNDARY_RECEIPT, 2000)
			if dispatched.failure != .None {return dispatched}
			run.staged = dispatched.changed
			return jobs.finish(image, subject, run.id, run.attempt, BOUNDARY_RECEIPT, 2000, .Succeeded)
		}
		live := run.f.a
		for second in ([]i64{61, 121}) {
			admitted := jobs.admit(image, live, capacity_item(live, 0, second), .Collapsed)
			if admitted.failure != .None {return admitted}
			if !admitted.changed {return {.Internal, 0, false}}
		}
		row := jobs.binding(image, live.subject)
		if row == nil {return {.Missing, 0, false}}
		run.staged = row.watermark == 121 && image.entry_count == 8189
		// Include staged clock and preference changes in the rollback check.
		row.clock.last_checked = 121
		row.prefer_manual = true
		return jobs.admit(image, live, capacity_item(live, 0, 181))
	}

	@(private = "file")
	capacity_tx_cleanup :: proc(t: ^testing.T, owner: posix.FD) {
		dir := posix.openat(owner, CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		// Provision cleans up its staging directory on failure.
		if dir < 0 {return}
		testing.expect_value(t, posix.unlinkat(dir, IMAGE, {}), .OK)
		testing.expect_value(t, posix.unlinkat(dir, LOCK, {}), .OK)
		testing.expect_value(t, posix.close(dir), .OK)
		testing.expect_value(t, posix.unlinkat(owner, CHILD, {.REMOVEDIR}), .OK)
	}

	@(private = "file")
	capacity_transaction :: proc(t: ^testing.T, f: Capacity_Fixture, reconcile: bool) {
		// Use Darwin's per-user temp directory, independent of HOME and TMPDIR.
		base, canonical: [1024]u8
		n := posix.confstr(posix.CS(65537), raw_data(base[:]), len(base))
		if !testing.expect(t, 1 < n && n <= len(base)) {return}
		real := posix.realpath(cstring(raw_data(base[:])), raw_data(canonical[:]))
		if !testing.expect(t, real != nil) {return}
		path: [1100]u8
		at := copy(path[:], string(real))
		copy(path[at:], "/topic-job-capacity.XXXXXXXX")
		dir := posix.mkdtemp(raw_data(path[:]))
		if !testing.expect(t, dir != nil) {return}
		defer testing.expect_value(t, posix.rmdir(cstring(dir)), .OK)
		owner := posix.open(cstring(dir), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, owner >= 0) {return}
		defer testing.expect_value(t, posix.close(owner), .OK)
		defer capacity_tx_cleanup(t, owner)
		owner_id, known := fd_identity(i32(owner))
		if !testing.expect(t, known) {return}

		run := Capacity_Transaction{t = t, f = f, reconcile = reconcile}
		run.f.header.owner = owner_id
		run.f.a.subject.device, run.f.a.subject.inode = owner_id.device, owner_id.inode
		run.f.b.subject.device, run.f.b.subject.inode = owner_id.device, owner_id.inode
		if !testing.expect_value(t, with_image(i32(owner), true, true, &run, capacity_recheck, capacity_tx_seed),
		                         jobs.Result{.None, 0, true}) {return}
		if !testing.expect_value(t, with_image(i32(owner), false, false, &run, capacity_recheck, capacity_tx_read),
		                         jobs.Result{.None, 0, false}) {return}
		before := run.digest
		testing.expect_value(t, with_image(i32(owner), true, false, &run, capacity_recheck, capacity_tx_apply),
		                     jobs.Result{.Exhausted, 0, false})
		testing.expect(t, run.staged, "earlier changes must reach the staged image before the final refusal")
		if !testing.expect_value(t, with_image(i32(owner), false, false, &run, capacity_recheck, capacity_tx_read),
		                         jobs.Result{.None, 0, false}) {return}
		testing.expect(t, before == run.digest, "reopened image must match before the failed transaction")
	}
}

@(private = "file")
codec_capacity :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, a)
	if !testing.expect(t, err == nil) {return}
	fixture, ok := capacity_seed(t, image, a)
	if !ok {return}

	admission_refusals := 0
	for entries in ([]int{8190, 8189, 8188}) {
		admission_refusals += capacity_admission_witness(t, fixture, entries)
	}
	// The parent admits all three requests. Count only the exact refusal
	// tuple, so an unrelated failure or a changed image cannot satisfy it.
	testing.expect_value(t, admission_refusals, 3)
	for held in ([]jobs.Stage{.Invalid, .Queued, .Claimed, .Dispatched}) {
		capacity_exact_fit(t, fixture, held)
	}
	capacity_fence(t, fixture, false)
	capacity_fence(t, fixture, true)
	capacity_other_limits(t, fixture)

	legacy_refusals := 0
	for spec in ([]Capacity_Legacy{
		{stage = .Queued, free_slots = 0, padding = 5},
		{stage = .Queued, free_slots = 1, padding = 2, competing = true},
		{stage = .Queued, free_slots = 2, padding = 3},
		{stage = .Claimed, free_slots = 0, padding = 4},
		{stage = .Claimed, free_slots = 1, padding = 3},
		{stage = .Claimed, free_slots = 2, competing = true},
		{stage = .Claimed, free_slots = 0, padding = 4, offered = true},
		{stage = .Claimed, free_slots = 1, padding = 3, offered = true},
		{stage = .Claimed, free_slots = 1, padding = 3, offered = true, refuse = true},
		{stage = .Claimed, free_slots = 2, padding = 2, offered = true},
		{stage = .Dispatched, free_slots = 0, padding = 3, offered = true},
		{stage = .Dispatched, free_slots = 1, padding = 2, offered = true},
	}) {
		legacy_refusals += capacity_legacy(t, fixture, spec)
	}
	// Only the physically full claim is refused by the parent. The guard
	// also refuses both remaining unsafe claims and all three new Marks.
	testing.expect_value(t, legacy_refusals, 6)
	when ODIN_OS == .Darwin {
		capacity_transaction(t, fixture, false)
		capacity_transaction(t, fixture, true)
		codec_byte_budget(t)
	}
}
