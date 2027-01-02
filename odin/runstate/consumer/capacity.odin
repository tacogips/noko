package main

import "core:fmt"
import "core:strings"
import fc "../../flowcore"
import rs ".."

// Acyclic plans can consume the entire issue budget without synthetic
// scheduler state. 128 steps + 18*(8-1) + (3-1) = 256 issues. One extra
// item on the last wave leaves no ticket for step 127.
capacity_case :: proc(spaces: []rs.Workspace, over: bool) {
	b: strings.Builder
	defer strings.builder_destroy(&b)
	fmt.sbprint(&b, `{"format":"noko-local-v1","id":"bounds","entryStepId":"s0","nodes":[{"id":"val","kind":"literal","text":"ok"},{"id":"copy","kind":"pass"}],"steps":[`)
	for i in 0..<128 {
		if i > 0 {fmt.sbprint(&b, ",")}
		node := "copy" if i > 0 && i <= 38 else "val"
		fmt.sbprintf(&b, `{{"id":"s%d","nodeId":"%s"}}`, i, node)
	}
	fmt.sbprint(&b, `],"transitions":[`)
	for i in 0..<127 {
		if i < 38 && i%2 == 1 {continue}
		if i > 0 {fmt.sbprint(&b, ",")}
		if i < 38 {
			items := string(`"a","b","c","d","e","f","g","h"`)
			if i == 36 {items = `"a","b","c","d"` if over else `"a","b","c"`}
			fmt.sbprintf(&b, `{{"fromStepId":"s%d","target":{{"kind":"fanout","targetStepId":"s%d","joinStepId":"s%d","fanoutDecl":{{"items":[%s],"concurrency":1}}}}}}`, i, i+1, i+2, items)
		} else {
			fmt.sbprintf(&b, `{{"fromStepId":"s%d","target":{{"kind":"local","toStepId":"s%d"}}}}`, i, i+1)
		}
	}
	fmt.sbprint(&b, "]}")
	plan, code := fc.plan_compile(transmute([]u8)strings.to_string(b), context.allocator)
	assert(code == .None)
	defer fc.plan_release(&plan)
	s, scratch := &spaces[0], &spaces[1]
	h := rs.Header{identity={run_id=7, definition={0=1}, policy={0=2}}, limit=256, deadline_ms=30}
	assert(rs.create(s, plan, h))
	direct, ok := fc.sched_init(plan, 7, 256)
	assert(ok)
	for serial in 1..=256 {
		t, issued := fc.sched_issue(&direct)
		assert(issued && t.serial == u32(serial))
		if serial == 256 {assert(t.step == (126 if over else 127))}
		r := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Reserve}}, scratch)
		assert(r.status == .Prepared && r.record.issued_count == 1 && r.record.issued[0].ticket == t)
		key := r.record.issued[0]
		s, scratch = scratch, s
		dispatch := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Dispatch, key=key}}, scratch)
		assert(dispatch.status == .Prepared)
		s, scratch = scratch, s
		route: fc.Route
		if t.wave == 0 {route = fc.plan_route(plan, t.step, transmute([]u8)string("ok"))}
		assert(fc.sched_settle_success(&direct, t, route))
		finish := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Complete, key=key, outcome=.Success}}, scratch)
		assert(finish.status == .Prepared)
		s, scratch = scratch, s
	}
	_, extra := fc.sched_issue(&direct)
	assert(!extra && direct.used == 256)
	refused := rs.prepare(s, plan, h.identity, rs.head_revision(s), {}, {event={op=.Reserve}}, scratch)
	if over {
		assert(refused.status == .Prepared && refused.record.issued_count == 0 && direct.cause == .Step_Limit)
		s = scratch
	} else {
		assert(refused.status == .Frozen && direct.cause == .Succeeded)
	}
	end, output, valid := rs.terminal_result(s)
	assert(valid && end.used == 256)
	if over {assert(end.cause == .Step_Limit && output == "")}
	else {assert(end.cause == .Succeeded && output == "ok")}
}
