#+test
package runstore

import "core:testing"
import "core:thread"
import rs "../runstate"

Generation_Worker :: struct {
	counter: ^u64,
	values: [128]u64,
	accepted: [128]bool,
}

generation_worker :: proc(t: ^thread.Thread) {
	w := (^Generation_Worker)(t.data)
	for i in 0..<len(w.values) {
		w.values[i], w.accepted[i] = next_generation_from(w.counter)
	}
}

@(test)
generation_concurrent_allocation_is_unique_and_saturates :: proc(t: ^testing.T) {
	// Fewer tokens remain than requests: every token must be issued once,
	// and the remaining calls must fail without recycling zero or wrapping.
	counter: u64 = max(u64) - 500
	workers: [8]Generation_Worker
	threads: [8]^thread.Thread
	started := 0
	for i in 0..<len(workers) {
		workers[i].counter = &counter
		threads[i] = thread.create(generation_worker)
		if threads[i] == nil {break}
		threads[i].data = &workers[i]
		thread.start(threads[i])
		started += 1
	}
	for i in 0..<started {
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	testing.expect_value(t, started, len(workers))
	if started != len(workers) {return}
	seen: [500]bool
	count := 0
	for &worker in workers {
		for i in 0..<len(worker.values) {
			value := worker.values[i]
			if !worker.accepted[i] {
				testing.expect_value(t, value, u64(0))
				continue
			}
			testing.expect(t, value > max(u64) - 500)
			index := int(value - (max(u64) - 499))
			if index >= 0 && index < len(seen) {
				testing.expect(t, !seen[index])
				seen[index] = true
			}
			count += 1
		}
	}
	testing.expect_value(t, count, len(seen))
	testing.expect_value(t, counter, max(u64))
}

@(test)
generation_never_wraps_or_reuses :: proc(t: ^testing.T) {
	counter: u64
	first, ok1 := next_generation_from(&counter)
	second, ok2 := next_generation_from(&counter)
	testing.expect(t, ok1 && ok2 && first == 1 && second == 2)
	counter = max(u64) - 1
	last, ok3 := next_generation_from(&counter)
	none, ok4 := next_generation_from(&counter)
	testing.expect(t, ok3 && last == max(u64) && !ok4 && none == 0 && counter == max(u64))
	_, nil_ok := next_generation_from(nil)
	testing.expect(t, !nil_ok)
}

@(test)
cursor_fences_owner_workspace_and_rebuild :: proc(t: ^testing.T) {
	owner: Owner
	owner.self = &owner
	owner.live = true
	owner.pid = 42
	owner.generation = 7
	head, other := new(rs.Workspace), new(rs.Workspace)
	defer free(head)
	defer free(other)
	head.header.identity.run_id = 9
	head.revision = 1
	summary := Summary{identity = head.header.identity, revision = 1}
	stamp, reason := install_cursor(&owner, 7, 42, head, summary)
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, cursor_valid(&owner, 7, 42, stamp, head))
	testing.expect(t, !cursor_valid(&owner, 7, 43, stamp, head))
	testing.expect(t, !cursor_valid(&owner, 8, 42, stamp, head))
	testing.expect(t, !cursor_valid(&owner, 7, 42, stamp, other))
	copy := owner
	testing.expect(t, !cursor_valid(&copy, 7, 42, stamp, head))
	next, next_reason := install_cursor(&owner, 7, 42, head, summary)
	testing.expect_value(t, next_reason, Reason.None)
	testing.expect(t, next.cursor == stamp.cursor+1 && !cursor_valid(&owner, 7, 42, stamp, head))
	testing.expect(t, cursor_valid(&owner, 7, 42, next, head))
	_, invalid := install_cursor(&owner, 7, 42, nil, summary)
	testing.expect_value(t, invalid, Reason.Invalid)
	testing.expect(t, !cursor_valid(&owner, 7, 42, next, head))
	owner.cursor = max(u64)
	_, exhausted := install_cursor(&owner, 7, 42, head, summary)
	testing.expect_value(t, exhausted, Reason.Limit)
	owner.poisoned = true
	testing.expect(t, !owner_valid(&owner, 7, 42))
}

@(test)
owner_and_stamp_mutations_cannot_authorize_cursor :: proc(t: ^testing.T) {
	owner: Owner
	owner.self = &owner
	owner.live = true
	owner.pid = 42
	owner.generation = 7
	head := new(rs.Workspace)
	defer free(head)
	head.header.identity.run_id = 9
	head.revision = 1
	summary := Summary{identity = head.header.identity, revision = 1}
	stamp, reason := install_cursor(&owner, 7, 42, head, summary)
	testing.expect_value(t, reason, Reason.None)
	bad := stamp
	bad.digest[0] = 1
	testing.expect(t, !cursor_valid(&owner, 7, 42, bad, head))
	bad = stamp
	bad.identity.run_id += 1
	testing.expect(t, !cursor_valid(&owner, 7, 42, bad, head))
	bad = stamp
	bad.revision += 1
	testing.expect(t, !cursor_valid(&owner, 7, 42, bad, head))
	bad = stamp
	bad.cursor = 0
	testing.expect(t, !cursor_valid(&owner, 7, 42, bad, head))
	bad = stamp
	bad.generation += 1
	testing.expect(t, !cursor_valid(&owner, 7, 42, bad, head))
	_, denied := install_cursor(&owner, 8, 42, head, summary)
	testing.expect_value(t, denied, Reason.Ownership_Lost)
	testing.expect(t, cursor_valid(&owner, 7, 42, stamp, head))
	head.revision += 1
	testing.expect(t, !cursor_valid(&owner, 7, 42, stamp, head))
	head.revision -= 1
	owner.live = false
	testing.expect(t, !cursor_valid(&owner, 7, 42, stamp, head))
	testing.expect(t, !owner_valid(nil, 7, 42))
	testing.expect(t, !owner_valid(&owner, 0, 0))
}
