#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(test)
watch_static_refills_without_relaxing_legacy_batch_funding :: proc(t: ^testing.T) {
	source :: `{"format":"noko-local-v1","id":"refill","entryStepId":"seed",
		"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"work","kind":"pass"},{"id":"join","kind":"pass"}],
		"steps":[{"id":"seed","nodeId":"seed"},{"id":"work","nodeId":"work"},{"id":"join","nodeId":"join"}],
		"transitions":[{"fromStepId":"seed","target":{"kind":"fanout","targetStepId":"work",
		"joinStepId":"join","fanoutDecl":{"items":["0","1","2","3"],"concurrency":2}}}]}`
	plan, code := fc.plan_compile(transmute([]u8)string(source), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	live, live_err := new([2]Workspace, context.allocator)
	if !testing.expect(t, live_err == nil && live != nil) {return}
	defer free(live)
	replayed, replay_err := new([2]Workspace, context.allocator)
	if !testing.expect(t, replay_err == nil && replayed != nil) {return}
	defer free(replayed)
	a, b := &live[0], &live[1]
	for variant in 0 ..< 3 {
		h := Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
		            limit = 6, deadline_ms = 1000}
		if variant != 0 {h.monitored, h.stall_ms, h.watch = true, 10, .Normal}
		if variant == 2 {h.limit = 4} // Only one unit remains at the next two-item group.
		if !testing.expect(t, create(a, plan, h)) {return}
		cur, scratch := a, b
		log: Journal
		keys: [3]Key // source, held worker and fast sibling
		prefix := [?]struct {op: Operation, key_index: int}{
			{.Reserve, 0}, {.Dispatch, 0}, {.Complete, 0},
			{.Reserve, 1}, {.Dispatch, 1},
			{.Reserve, 2}, {.Dispatch, 2}, {.Complete, 2},
		}
		for action, i in prefix {
			op := action.op
			event := Event{op = op}
			if op != .Reserve {event.key = keys[action.key_index]}
			if op == .Complete {event.outcome = .Success}
			d := prepare(cur, plan, h.identity, cur.revision, {now_ms = u64(i+1)}, {event = event}, scratch)
			if !testing.expect_value(t, d.status, Status.Prepared) {return}
			log.records[log.n] = d.record
			log.n += 1
			if op == .Reserve {
				key := d.record.issued[0]
				if !testing.expect(t, d.record.issued_count == 1 && key.ticket.serial == u32(action.key_index+1)) {return}
				keys[action.key_index] = key
			}
			cur, scratch = scratch, cur
		}

		reserve := Command{event = {op = .Reserve}}
		next := prepare(cur, plan, h.identity, cur.revision, {now_ms = 9}, reserve, scratch)
		if variant == 1 {
			if !testing.expect_value(t, next.status, Status.Prepared) {return}
			testing.expect(t, next.record.issued_count == 1 && next.record.issued[0].ticket.item == 2)
			testing.expect(t, scratch.active_n == 2 && scratch.active[0].key == keys[1])
			log.records[log.n] = next.record
			log.n += 1
			cur, scratch = scratch, cur
			full := prepare(cur, plan, h.identity, cur.revision, {now_ms = 10}, reserve, scratch)
			testing.expect_value(t, full.status, Status.Idle)
		} else {
			if !testing.expect_value(t, next.status, Status.Idle) {return}
			complete := Command{event = {op = .Complete, key = keys[1], outcome = .Success}}
			done := prepare(cur, plan, h.identity, cur.revision, {now_ms = 10}, complete, scratch)
			if !testing.expect_value(t, done.status, Status.Prepared) {return}
			log.records[log.n] = done.record
			log.n += 1
			cur, scratch = scratch, cur
			next = prepare(cur, plan, h.identity, cur.revision, {now_ms = 11}, reserve, scratch)
			if !testing.expect_value(t, next.status, Status.Prepared) {return}
			if variant == 0 {
				testing.expect(t, next.record.issued_count == 1 && next.record.issued[0].ticket.item == 2)
			} else {
				end := next.record.terminal
				testing.expect(t, next.record.issued_count == 0 && end.cause == .Step_Limit &&
				               end.used == 3 && end.uncertain_count == 0)
			}
			log.records[log.n] = next.record
			log.n += 1
			cur, scratch = scratch, cur
		}
		head, ok := rebuild(&replayed[0], &replayed[1], plan, h, h.identity, cur.revision, read_next, &log)
		testing.expect(t, ok && head != nil && head^ == cur^)
	}
}
