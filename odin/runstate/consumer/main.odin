package main

import "base:runtime"
import "core:mem"
import "core:fmt"
import fc "../../flowcore"
import rs ".."

Fail_Alloc :: struct {
	count, fail_at, live: int,
}

fail_alloc_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	fa := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
		fa.live += 1
	case .Free:
		if old_memory != nil {
			fa.live -= 1
		}
	case .Resize, .Resize_Non_Zeroed:
		fa.count += 1
		if fa.count == fa.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
}

fixture :: `{"format":"noko-local-v1","id":"consumer","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"agent","kind":"agent"},{"id":"copy","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"agent"},{"id":"end","nodeId":"copy"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"end","fanoutDecl":{"items":["same","same","same","same","same","same","same","same"],"concurrency":2}}}]}`

exercise :: proc(a: mem.Allocator, fa: ^Fail_Alloc) -> bool {
	plan, code := fc.plan_compile(transmute([]u8)string(fixture), a)
	if code != .None {
		assert(plan == nil && code == .Out_Of_Memory)
		return false
	}
	defer fc.plan_release(&plan)
	spaces, err := make([]rs.Workspace, 2, a)
	if err != nil {return false}
	defer delete(spaces, a)
	job0, err0 := make([]u8, fc.MAX_JOINED_BYTES, a)
	if err0 != nil {return false}
	defer delete(job0, a)
	job1, err1 := make([]u8, fc.MAX_JOINED_BYTES, a)
	if err1 != nil {return false}
	defer delete(job1, a)
	// Detect any use of the implicit allocator after setup.
	allocations := fa.count
	context.allocator = a
	context.temp_allocator = a
	s, scratch := &spaces[0], &spaces[1]
	h := rs.Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}, limit = 10, deadline_ms = 30}
	assert(rs.create(s, plan, h))
	direct, ok := fc.sched_init(plan, 1, 10)
	assert(ok)
	for {
		_, terminal := rs.terminal_view(s)
		if terminal {break}
		revision := rs.head_revision(s)
		assert(revision < 40)
		active := rs.active_view(s)
		c := rs.Command{event = {op = .Reserve}}
		d := rs.prepare(s, plan, h.identity, revision, {}, c, scratch)
		issue := d.status == .Prepared
		if !issue {
			assert(d.status == .Idle && len(active) > 0)
			entry := active[len(active)-1]
			c.key = entry.key
			if entry.phase == .Reserved {
				kind, input, accepted := rs.reservation_input(s, plan, entry.key)
				assert(accepted)
				if kind == .Agent {assert(input == "same")}
				if kind == .Pass {assert(len(input) == fc.MAX_JOINED_BYTES)}
				c.op = .Dispatch
			} else {
				c.op, c.outcome = .Complete, .Success
				if entry.key.ticket.wave != 0 {
					job := job0 if entry.key.ticket.item%2 == 0 else job1
					c.payload = job[:fc.MAX_TEXT_BYTES]
					for &b in c.payload {b = 1}
				}
				route: fc.Route
				if entry.key.ticket.serial == 1 {route = fc.plan_route(plan, 0, transmute([]u8)string("go"))}
				assert(fc.sched_settle_success(&direct, entry.key.ticket, route))
			}
			d = rs.prepare(s, plan, h.identity, revision, {}, c, scratch)
		}
		assert(d.status == .Prepared)
		if issue {
			ticket, did := fc.sched_issue(&direct)
			assert(did && d.record.issued_count == 1 && d.record.issued[0].ticket == ticket)
		}
		for &b in c.payload {b = 255}
		s, scratch = scratch, s
	}
	end, text, success := rs.terminal_result(s)
	assert(success && end.cause == .Succeeded && end.used == 10)
	assert(len(text) == 196633 && text[0] == '[' && text[len(text)-1] == ']')
	pos := 1
	for i in 0..<8 {
		if i > 0 {assert(text[pos] == ','); pos += 1}
		assert(text[pos] == '"')
		pos += 1
		for _ in 0..<4096 {
			assert(text[pos:pos+6] == `\u0001`)
			pos += 6
		}
		assert(text[pos] == '"')
		pos += 1
	}
	assert(pos == len(text)-1 && allocations == fa.count)
	return true
}

main :: proc() {
	branch_matrix()
	base: Fail_Alloc
	assert(exercise({procedure = fail_alloc_proc, data = &base}, &base))
	assert(base.live == 0 && base.count >= 4)
	for site in 1..=base.count {
		fa := Fail_Alloc{fail_at = site}
		assert(!exercise({procedure = fail_alloc_proc, data = &fa}, &fa))
		assert(fa.live == 0 && fa.count >= site)
	}
	fmt.printfln("runstate consumer ok: %d allocation sites, 196633 bytes", base.count)
}
