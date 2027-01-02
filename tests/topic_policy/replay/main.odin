// Replays traces of tests/topic_policy/model.qnt through the public production
// decisions of odin/topics. After every step the state is encoded and decoded
// by the public image codec and the decoded copy is compared, so persisted
// metadata is judged too. Expected values come only from the trace.
package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tp "../../../odin/topics"
import store "../../../odin/topics/store"
import wb "../../../odin/workboard"

BOT :: tp.MainBot_ID(1)
TOPIC :: "topic:repo"
TITLE :: "repo"
ROOT :: "/synthetic/repo"
NODE :: "node-a"
EXACT_CHECKOUT := [1]string{"checkout:repo"}
MAX_ROWS :: 64
EVENT_NAMES := [5]string{"Created", "Policy_Set", "Admitted", "Paused", "Archived"}
EVENT_KINDS := [5]tp.Event_Kind{.Created, .Policy_Set, .Admitted, .Paused, .Archived}
// The empty placement of a missing topic.
NOT_PLACED :: u64(99)

Obs :: struct {
	present, kind, root, mode, lists, life, revision: u64,
	cold, warm:                                      u64,
	events:                                          [MAX_ROWS]u64,
	n_events:                                        int,
	receipts:                                        [MAX_ROWS]u64, // request, revision, current
	n_receipts:                                      int,
}

Action :: struct {
	op:                                      string,
	kind, root, sync, lists, key, req: u64,
}
Expected :: struct {
	cur:    Obs,
	status: string,
}
Replay_State :: struct {
	state:   ^tp.State,
	cur:     Obs,
	status:  string,
	// Requests in first recorded order with their recorded revisions.
	asked:   [MAX_ROWS]tp.Receipt,
	n_asked: int,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

placement_index :: proc(name: string) -> (u64, bool) {
	switch name {
	case "": return NOT_PLACED, true
	case "Node_Excluded": return u64(tp.Placement.Node_Excluded), true
	case "Unsupported_Remote": return u64(tp.Placement.Unsupported_Remote), true
	case "Checkout_Missing": return u64(tp.Placement.Checkout_Missing), true
	}
	return 0, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "kind", "root", "sync", "lists", "key", "req"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.kind = num(r, "kind") or_return
	v.root = num(r, "root") or_return
	v.sync = num(r, "sync") or_return
	v.lists = num(r, "lists") or_return
	v.key = num(r, "key") or_return
	v.req = num(r, "req") or_return
	if v.kind > 3 || v.root > 1 || v.sync > 3 || v.lists > 2 {return {}, bad("input outside model")}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"present", "kind", "root", "mode", "lists", "life", "rev", "events", "receipts", "cold", "warm"}) or_return
	present := q.expect_bool(q.field_value(r, "present")) or_return
	m := &e.cur
	m.present = present ? 1 : 0
	m.kind = num(r, "kind") or_return
	m.root = num(r, "root") or_return
	m.mode = num(r, "mode") or_return
	m.lists = num(r, "lists") or_return
	m.life = num(r, "life") or_return
	m.revision = num(r, "rev") or_return
	for name, i in ([2]string{"cold", "warm"}) {
		text := q.expect_string(q.field_value(r, name)) or_return
		index, ok := placement_index(text)
		if !ok {return {}, bad("unknown placement")}
		if i == 0 {m.cold = index} else {m.warm = index}
	}
	events := q.expect_list(q.field_value(r, "events")) or_return
	for x in events {
		name := q.expect_string(x) or_return
		found := false
		for known, i in EVENT_NAMES {
			if known == name && m.n_events < MAX_ROWS {
				m.events[m.n_events] = u64(EVENT_KINDS[i])
				m.n_events += 1
				found = true
			}
		}
		if !found {return {}, bad("unknown event")}
	}
	receipts := q.expect_list(q.field_value(r, "receipts")) or_return
	for x in receipts {
		rr := q.expect_record(x) or_return
		q.require_exact_fields(rr, {"req", "rev"}) or_return
		if m.n_receipts + 3 > MAX_ROWS {return {}, bad("too many receipts")}
		rev := num(rr, "rev") or_return
		m.receipts[m.n_receipts] = num(rr, "req") or_return
		m.receipts[m.n_receipts + 1] = rev
		m.receipts[m.n_receipts + 2] = rev == m.revision ? 1 : 0
		m.n_receipts += 3
	}
	return e, nil
}

topic :: proc() -> tp.Topic_ID {
	id, _ := wb.topic_make(TOPIC)
	return id
}

setting :: proc(index: u64) -> (p: tp.Policy) {
	switch index {
	case 1:
		p.restrict_nodes = true
	case 2:
		p.restrict_nodes = true
		tp.list_add(&p.tags, "rust")
		tp.list_add(&p.nodes, NODE)
		tp.list_add(&p.workflows, "wf")
	}
	return
}

setting_index :: proc(p: tp.Policy) -> u64 {
	for i in u64(0) ..= 2 {
		if setting(i) == p {return i}
	}
	return NOT_PLACED
}

// Observe a decoded copy of the state through the public reads.
observe :: proc(s: ^Replay_State) -> bool {
	image, why := store.encode(s.state, context.allocator)
	if why != .None {return false}
	defer delete(image)
	decoded, dwhy := store.decode(image, context.allocator)
	if dwhy != .None {return false}
	defer tp.state_free(decoded)

	m: Obs
	m.cold, m.warm = NOT_PLACED, NOT_PLACED
	view, gwhy := tp.get(decoded, BOT, topic())
	if gwhy == .None {
		m.present = 1
		m.kind = u64(view.repository.kind)
		if view.repository.root.n > 0 {
			m.root = tp.root_string(&view.repository.root) == ROOT ? 1 : NOT_PLACED
		}
		m.mode = u64(view.repository.mode)
		m.lists = setting_index(view.policy)
		m.life = u64(view.life)
		m.revision = u64(view.revision)
		m.cold = u64(tp.topic_placement(view.id, &view.repository, &view.policy, tp.Candidate{node = NODE}))
		m.warm = u64(tp.topic_placement(view.id, &view.repository, &view.policy, tp.Candidate{node = NODE, capabilities = EXACT_CHECKOUT[:]}))
		page := tp.history(decoded, view.id, tp.Cursor{BOT, view.id, 0}, tp.MAX_HISTORY)
		if page.reason != .None {return false}
		for i in 0 ..< int(page.n) {
			m.events[i] = u64(page.events[i].kind)
		}
		m.n_events = int(page.n)
		for i in 0 ..< s.n_asked {
			rc := s.asked[i]
			state, rwhy := tp.receipt_lookup(decoded, BOT, view.id, tp.Key{BOT, view.id, rc.revision}, rc.request)
			if rwhy != .None || (state != .Current && state != .Revoked) {return false}
			m.receipts[m.n_receipts] = u64(rc.request)
			m.receipts[m.n_receipts + 1] = u64(rc.revision)
			m.receipts[m.n_receipts + 2] = state == .Current ? 1 : 0
			m.n_receipts += 3
		}
	}
	// Every recorded receipt is one the harness asked for.
	if int(decoded.n_receipts) != s.n_asked {return false}
	s.cur = m
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	state, ok := tp.state_new(context.allocator)
	if !ok {return false}
	s.state = state
	s.status = "Ok"
	return observe(s)
}

status_name :: proc(r: tp.Reason) -> string {
	#partial switch r {
	case .None: return "Ok"
	case .Stale: return "Stale"
	case .Missing: return "Missing"
	case .Duplicate: return "Duplicate"
	case .Invalid: return "Invalid"
	case .No_Op: return "No_Op"
	case .Not_Active: return "Not_Active"
	case .Conflict: return "Conflict"
	case .Illegal_Transition: return "Illegal_Transition"
	case .Not_Repository: return "Not_Repository"
	case .Remote_Ref_Unsupported: return "Remote_Ref_Unsupported"
	}
	return "Unmodelled"
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if s.state == nil {return false}
	steps += 1
	id := topic()
	key := tp.Key{BOT, id, tp.Revision(a.key)}
	if a.op == "admit" {
		r := tp.admit(s.state, BOT, id, key, tp.Request_ID(a.req))
		s.status = status_name(r.reason)
		if r.reason == .None && r.fresh {
			if s.n_asked >= MAX_ROWS {return false}
			s.asked[s.n_asked] = tp.Receipt{tp.Request_ID(a.req), id, key.revision}
			s.n_asked += 1
		}
		return observe(s)
	}
	op: tp.Op
	switch a.op {
	case "create":
		request := tp.Repository_Request{kind = tp.Topic_Kind(a.kind), sync = tp.Sync_Request(a.sync)}
		if a.root == 1 {
			root, ok := tp.root_make(ROOT)
			if !ok {return false}
			request.root = root
		}
		op = tp.Create{title = TITLE, policy = setting(a.lists), repository = request}
	case "replace": op = tp.Set_Policy{policy = setting(a.lists), sync = tp.Sync_Request(a.sync)}
	case "pause": op = tp.Pause{}
	case "archive": op = tp.Archive{}
	case: return false
	}
	r := tp.apply(s.state, tp.Command{bot = BOT, target = id, key = key, order = s.state.order, op = op})
	s.status = status_name(r.reason)
	return observe(s)
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want, got := e.cur, s.cur
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "cur.present", want.present, got.present) && ok
	ok = q.check_field(diffs, "cur.kind", want.kind, got.kind) && ok
	ok = q.check_field(diffs, "cur.root", want.root, got.root) && ok
	ok = q.check_field(diffs, "cur.mode", want.mode, got.mode) && ok
	ok = q.check_field(diffs, "cur.lists", want.lists, got.lists) && ok
	ok = q.check_field(diffs, "cur.life", want.life, got.life) && ok
	ok = q.check_field(diffs, "cur.revision", want.revision, got.revision) && ok
	ok = q.check_field(diffs, "cur.cold", want.cold, got.cold) && ok
	ok = q.check_field(diffs, "cur.warm", want.warm, got.warm) && ok
	ok = q.check_list(diffs, "cur.events", want.events[:want.n_events], got.events[:got.n_events]) && ok
	ok = q.check_list(diffs, "cur.receipts", want.receipts[:want.n_receipts], got.receipts[:got.n_receipts]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	tp.state_free(s.state)
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "topicpolicy", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
