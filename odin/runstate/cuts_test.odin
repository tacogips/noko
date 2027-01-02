#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(private)
CUT_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

// A fake exclusive store. The only side-effect boundary is the acknowledged
// winning Dispatch. Losing a reply after commit must not grant a second launch.
@(private)
Store_Cut :: enum {Before, Lost_Ack, After}

@(private)
Cut_Store :: struct {
	j: Journal,
	epoch: int,
	launches: [5]int,
	blob: [32][16]u8,
}

@(private)
append_cut :: proc(store: ^Cut_Store, epoch: int, d: Decision, bytes: []u8, cut: Store_Cut) -> bool {
	j := &store.j
	if epoch != store.epoch || d.status != .Prepared || d.record.expected != u64(j.n+1) ||
	   cut == .Before {return false}
	i := j.n
	j.records[i] = d.record
	if len(bytes) != 0 {
		copy(store.blob[i][:], bytes)
		j.bytes[i] = string(store.blob[i][:len(bytes)])
	}
	j.n += 1
	if cut == .Lost_Ack {return false}
	if d.record.event.op == .Dispatch {
		store.launches[d.record.event.key.ticket.serial] += 1
	}
	return true
}

@(private)
exercise_cut :: proc(t: ^testing.T, crash: int, cut: Store_Cut, overlap: bool) {
	p, code := fc.plan_compile(transmute([]u8)string(CUT_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	q, qc := fc.plan_compile(transmute([]u8)string(CUT_PLAN), context.allocator)
	testing.expect_value(t, qc, fc.Code.None)
	if q == nil {return}
	defer fc.plan_release(&q)
	h := Header{identity = {run_id = 41, definition = {0 = 7}, policy = {0 = 5}}, limit = 4, deadline_ms = 500}
	s, tmp := new(Workspace), new(Workspace)
	a, b := new(Workspace), new(Workspace)
	defer free(s)
	defer free(tmp)
	defer free(a)
	defer free(b)
	store := new(Cut_Store)
	defer free(store)
	testing.expect(t, create(s, p, h))
	keys: [5]Key
	// Dispatch the second sibling first. Cut both before and after the
	// first completion while the other child is still only reserved.
	ops := [12]Operation{.Reserve,.Dispatch,.Complete,.Reserve,.Reserve,.Dispatch,
		.Complete,.Dispatch,.Complete,.Reserve,.Dispatch,.Complete}
	serials := [12]int{1,1,1,2,3,3,3,2,2,4,4,4}
	if overlap {
		ops[6], ops[7] = .Dispatch, .Complete
		serials[6], serials[7] = 2, 3
	}
	for op, i in ops {
		k := serials[i]
		cmd := Command{event = {op = op}}
		if op != .Reserve {cmd.key = keys[k]}
		data := [2]u8{'v',u8(48+k)}
		if op == .Complete {
			cmd.outcome = .Success
			if k == 2 || k == 3 {cmd.payload = data[:]}
		}
		d := prepare(s, p, h.identity, s.revision, {now_ms = u64(i+1)}, cmd, tmp)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		if op == .Reserve {keys[k] = d.record.issued[0]}
		mode := cut if i == crash else Store_Cut.After
		ack := append_cut(store, 0, d, cmd.payload, mode)
		testing.expect(t, ack == (mode == .After))
		if mode != .Before {
			// A second writer holding the same expected revision loses.
			testing.expect(t, !append_cut(store, 0, d, cmd.payload, .After))
			s, tmp = tmp, s
		}
		data = {0xff,0xff}
		j := &store.j
		if len(cmd.payload) != 0 && mode != .Before {
			// A missing blob and a same-size substitution must both block
			// reconstruction. Neither failure can publish a usable prefix.
			saved := j.bytes[j.n-1]
			for bad in ([2]string{"","vx"}) {
				j.bytes[j.n-1] = bad
				j.cursor = 0
				partial, hydrated := rebuild(a,b,q,h,h.identity,u64(j.n+1),read_next,j)
				testing.expect(t,!hydrated && partial == nil && a.revision == 0 && b.revision == 0)
			}
			j.bytes[j.n-1] = saved
		}
		j.cursor = 0
		head, ok := rebuild(a,b,q,h,h.identity,u64(j.n+1),read_next,j)
		testing.expectf(t, ok && head^ == s^, "recovery step %d cut %v", i, mode)
		if !ok {return}
		if i != crash {continue}
		store.epoch += 1
		testing.expect(t, !append_cut(store,0,d,nil,.After))
		expected: [5]int
		for jx in 0..=i {
			if ops[jx] == .Dispatch && (jx < i || mode == .After) {expected[serials[jx]] += 1}
		}
		testing.expect(t, store.launches == expected)
		for count in expected {testing.expect(t, count <= 1)}
		recover := Command{event = {op = .Recover}}
		live := prepare(s,p,h.identity,s.revision,{now_ms = 99},recover,tmp)
		s^, tmp^ = {}, {}
		reopened := prepare(head,q,h.identity,head.revision,{now_ms = 99},recover,s)
		testing.expect(t, live == reopened)
		uncertain := 0
		for active in head.active[:head.active_n] {
			if active.phase == .Dispatched {uncertain += 1}
		}
		if head.terminal.cause != .None {
			testing.expect_value(t,reopened.status,Status.Frozen)
			_, output, frozen := terminal_result(head)
			testing.expect(t, frozen && output == `["v2","v3"]`)
		} else if head.active_n == 0 {
			testing.expect_value(t,reopened.status,Status.Idle)
		} else {
			testing.expect(t, append_cut(store,1,reopened,nil,.After))
			if uncertain != 0 {
				testing.expect_value(t,s.terminal.cause,Cause.Ambiguous)
				testing.expect_value(t,s.terminal.uncertain_count,u32(uncertain))
				for old in head.active[:head.active_n] {
					r, found := receipt(s,old.key.ticket)
					want := Disposition.Uncertain if old.phase == .Dispatched else Disposition.Unlaunched
					testing.expect(t,found && r.attempt == old.key.attempt && r.disposition == want)
				}
			} else {
				testing.expect_value(t,s.active_n,head.active_n)
				for old, slot in head.active[:head.active_n] {
					fresh := s.active[slot].key
					testing.expect(t, fresh.ticket == old.key.ticket && fresh.attempt > head.highest_attempt)
					stale := prepare(s,q,h.identity,s.revision,{now_ms = 100},
						{event = {op = .Dispatch, key = old.key}},tmp)
					testing.expect_value(t,stale.status,Status.Stale)
					testing.expect(t,!append_cut(store,1,stale,nil,.After))
				}
			}
			check_prefix(t,j,q,s)
		}
		testing.expect(t,store.launches == expected)
		return
	}
}

@(test)
test_all_commit_cuts :: proc(t: ^testing.T) {
	for crash in 0..<12 {
		for cut in Store_Cut {
			exercise_cut(t,crash,cut,false)
			exercise_cut(t,crash,cut,true)
		}
	}
}

// A failed blob staging operation occurs after the dispatch is durable but
// before any completion is proposed. Takeover must preserve uncertainty.
@(test)
test_failed_staging_after_dispatch :: proc(t: ^testing.T) {
	p, code := fc.plan_compile(transmute([]u8)string(CUT_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	q, qc := fc.plan_compile(transmute([]u8)string(CUT_PLAN), context.allocator)
	testing.expect_value(t, qc, fc.Code.None)
	if q == nil {return}
	defer fc.plan_release(&q)
	h := Header{identity = {run_id = 42, definition = {0 = 7}, policy = {0 = 5}}, limit = 4, deadline_ms = 500}
	s, scratch, a, b := new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer free(s); defer free(scratch); defer free(a); defer free(b)
	store := new(Cut_Store)
	defer free(store)
	testing.expect(t, create(s, p, h))
	key: Key
	for op, i in ([5]Operation{.Reserve, .Dispatch, .Complete, .Reserve, .Dispatch}) {
		cmd := Command{event = {op = op}}
		if op != .Reserve {cmd.key = key}
		if op == .Complete {cmd.outcome = .Success}
		d := prepare(s, p, h.identity, s.revision, {now_ms = u64(i+1)}, cmd, scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		if op == .Reserve {key = d.record.issued[0]}
		testing.expect(t, append_cut(store, 0, d, nil, .After))
		s, scratch = scratch, s
	}
	// No completion record or result bytes are appended when staging fails.
	store.epoch += 1
	store.j.cursor = 0
	head, ok := rebuild(a, b, q, h, h.identity, s.revision, read_next, &store.j)
	testing.expect(t, ok && head^ == s^)
	if !ok {return}
	s^, scratch^ = {}, {}
	for cmd in ([2]Command{{event = {op = .Complete, key = key, outcome = .Lost}}, {event = {op = .Stop, reason = .Internal}}}) {
		d := prepare(head, q, h.identity, head.revision, {now_ms = 10}, cmd, scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		end, output, terminal := terminal_result(scratch)
		want := Cause.Ambiguous if cmd.op == .Complete else Cause.Internal
		testing.expect(t, terminal && end.cause == want && output == "")
		r, found := receipt(scratch, key.ticket)
		testing.expect(t, found && r.disposition == .Uncertain)
	}
	d := prepare(head, q, h.identity, head.revision, {now_ms = 10}, {event = {op = .Recover}}, scratch)
	testing.expect_value(t, d.status, Status.Prepared)
	testing.expect(t, append_cut(store, 1, d, nil, .After))
	end, output, terminal := terminal_result(scratch)
	testing.expect(t, terminal && end.cause == .Ambiguous && output == "")
	r, found := receipt(scratch, key.ticket)
	testing.expect(t, found && r.disposition == .Uncertain && store.launches[key.ticket.serial] == 1)
}
