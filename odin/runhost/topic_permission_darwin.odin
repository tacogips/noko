#+build darwin
package runhost

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import th "../taskhandover"
import "core:mem"
import "core:sys/posix"

TOPIC_PERMISSION_MAX_REVISION :: rs.MAX_REVISION

Topic_Permission_Scope :: struct {
	root, topic, task, question: string,
	device, inode, generation, run_id, park: u64,
	digest: [64]u8,
}

Topic_Permission_Status :: enum {
	Unavailable, Ok, Scope, Stale, Cancelled, Busy, Indeterminate,
}

Topic_Permission_Snapshot :: struct {
	pin: th.Answer_Pin,
	binding, head_chain: [32]u8,
	version, fence, task_revision: u64,
	head, answer_revision: u64,
	answer: bool,
	answers, dispatches: int,
	current, pending, reserved, terminal, stopped, in_budget: bool,
	view_code: th.Answer_Code,
}

topic_permission_open :: proc(s: Topic_Permission_Scope) -> (i32, Topic_Permission_Status) {
	fd, device, inode, why := walk_root(s.root)
	if why != .None {return -1, .Unavailable}
	if device != s.device || inode != s.inode {
		if !release_slot({}, &fd) {return -1, .Indeterminate}
		return -1, .Scope
	}
	return fd, .Ok
}

Topic_Permission_Owner :: struct {
	owner: ^st.Owner,
	token: u64,
}

topic_permission_owner_bound :: proc(custody: Topic_Permission_Owner) -> bool {
	return st.owner_bound(custody.owner, custody.token) == .None
}

Topic_Permission_Use :: #type proc(ctx: rawptr, dir: i32, observation: Topic_Permission_Snapshot,
                                   custody: Topic_Permission_Owner) -> Topic_Permission_Status

// The callback and dir borrow end before the owner and descriptor are
// released. The checkout's existing owner.lock is the only writer fence.
topic_permission_owned :: proc(s: Topic_Permission_Scope, handover: string, ctx: rawptr,
                               use: Topic_Permission_Use, a: mem.Allocator) -> Topic_Permission_Status {
	if use == nil {return .Scope}
	dir, opened := topic_permission_open(s)
	if opened != .Ok {return opened}
	owner: st.Owner
	token, acquired := st.acquire_existing(&owner, dir, s.device, s.inode)
	why := permission_store_status(acquired.reason)
	if why == .Ok {
		observed, verified := topic_permission_read(s, handover, a)
		why = verified
		if why == .Ok {
			why = permission_store_status(st.owner_bound(&owner, token))
			if why == .Ok {why = use(ctx, dir, observed, {&owner, token})}
			if st.owner_bound(&owner, token) != .None {why = .Indeterminate}
		}
		if closed := st.close(&owner, token); closed.reason != .None {why = .Indeterminate}
	}
	if !release_slot({}, &dir) {why = .Indeterminate}
	return why
}

@(private)
permission_store_status :: proc(r: st.Reason) -> Topic_Permission_Status {
	#partial switch r {
	case .None: return .Ok
	case .Busy: return .Busy
	case .Stale: return .Stale
	case .Cancelled: return .Cancelled
	case .Unknown_Commit, .Ownership_Lost: return .Indeterminate
	}
	return .Unavailable
}

topic_permission_grant :: proc(req: ^Request) -> bool {
	return req.has_grant && plain_request(req) && !req.durable_window &&
	       request_given(req, false) == {.Agent} && fr.grant_valid(&req.grant)
}

// Compile recovery at the observed head using the same launch grammar, then
// run the ordinary guarded control with the native platform.
topic_permission_resume :: proc(run, root: string, revision: u64, grant: []string) -> (Request, bool) {
	buf: [20]u8
	return control_request(.Resume, run, root, task_u64_text(revision, &buf), "", grant)
}

topic_permission_control :: proc(req: Request, guard: ^Control_Guard, a: mem.Allocator) -> Control_Result {
	return control_execute(req, guard, native_platform(), a)
}

// A guarded caller already holds the run owner. Read a single sealed row and
// its source counters under a read transaction, then close before continuing.
topic_permission_read :: proc(s: Topic_Permission_Scope, handover: string, a: mem.Allocator) -> (Topic_Permission_Snapshot, Topic_Permission_Status) {
	park, parsed := th.answer_question_revision(s.question)
	if !parsed || park != s.park || park > rs.MAX_REVISION || !th.topic_ok(s.topic) ||
	   !th.task_id_ok(s.task) || s.generation == 0 || s.run_id == 0 ||
	   (handover != "" && !th.handover_id_ok(handover)) {return {}, .Scope}
	dir, opened := topic_permission_open(s)
	if opened != .Ok {return {}, opened}
	db := Task_Store{db_fd = -1}
	observed: Topic_Permission_Snapshot
	why := Topic_Permission_Status.Unavailable
	if task_store_open(&db, s.root, dir, s.device, s.inode, .Read) && !db.pristine && task_write(db.db, "BEGIN") {
		observed, why = permission_read_transaction(s, handover, db.db, a)
		if !task_write(db.db, "ROLLBACK") {why = .Indeterminate}
	}
	if db.db != nil && sqlite3_close(db.db) != 0 {why = .Indeterminate}
	if !release_slot({}, &db.db_fd) {why = .Indeterminate}
	if !release_slot({}, &dir) {why = .Indeterminate}
	if why != .Ok {return {}, why}
	dir, opened = topic_permission_open(s)
	if opened != .Ok {return {}, opened}
	if !release_slot({}, &dir) {return {}, .Indeterminate}
	return observed, .Ok
}

@(private)
permission_read_transaction :: proc(s: Topic_Permission_Scope, handover: string, db: rawptr,
                                    a: mem.Allocator) -> (Topic_Permission_Snapshot, Topic_Permission_Status) {
	s := s
	rows, err := make([]Task_Row, TASK_ROW_LIMIT, a)
	if err != .None {return {}, .Unavailable}
	defer delete(rows, a)
	n, loaded := task_load(db, s.topic, rows)
	if !loaded {return {}, .Unavailable}
	current := task_current(rows[:n], s.task)
	pick: ^Task_Row
	for &row in rows[:n] {
		if row.phase == .Sealed && row.generation == s.generation && task_text(&row.task) == s.task {
			pick = &row
			break
		}
	}
	if pick == nil {return {}, .Scope}
	if pick.run_id != s.run_id || pick.park_revision != s.park || task_text(&pick.question) != s.question ||
	   task_text(&pick.digest) != string(s.digest[:]) ||
	   (handover != "" && task_text(&pick.handover) != handover) {return {}, .Scope}
	head, found, read := task_load_head(db, s.topic, s.task)
	_, successor, checked := task_load_successor(db, s.topic, s.task, pick.generation + 1)
	if !found || !read || !checked {return {}, .Unavailable}
	live := current == pick && !successor && head.source_generation == s.generation && head.revision == 3
	ev, observed := task_evidence(s.root, s.run_id, s.park, a, s.device, s.inode)
	if observed == .Stale {return {}, .Unavailable} // the row already pinned this Park
	if observed != .None {return {}, permission_store_status(observed)}
	if pick.head_revision != s.park || pick.chain != ev.park_chain {return {}, .Unavailable}
	if !ev.lineage_valid {return {}, .Indeterminate}
	sealed, verified := task_verify_sealed_evidence(db, pick, live, ev)
	if verified != .None {return {}, .Unavailable}
	if sealed.presence {return {}, .Scope}

	view := th.Answer_View{
		found = true, current = sealed.current, terminal = sealed.terminal, needs_answer = sealed.needs_answer,
		presence = sealed.presence, generation = sealed.generation, run_id = sealed.run_id,
		question = task_text(&sealed.question_id),
	}
	copy(view.pin.handover[:], task_text(&sealed.handover))
	copy(view.pin.request[:], task_text(&sealed.request))
	view.pin.digest, view.pin.instance, view.pin.park_chain = sealed.digest, sealed.instance, sealed.park_chain
	out := Topic_Permission_Snapshot{
		pin = view.pin, binding = ev.binding, version = head.version, fence = head.fence, task_revision = head.revision,
		head = ev.head_revision, head_chain = ev.head_chain, current = live, pending = ev.pending, reserved = ev.live_reserved,
		terminal = sealed.terminal, stopped = ev.stopped || ev.cause == .Cancelled, in_budget = ev.in_budget,
		view_code = th.answer_view_code({s.generation, s.run_id, s.park, s.question}, view),
	}
	if ev.answered {
		if sealed.needs_answer || !permission_confirm_answer(s, ev) {return {}, .Indeterminate}
		out.answers, out.dispatches = ev.answers, ev.dispatches
		out.answer_revision, out.answer = ev.answer_revision, ev.answer_value
	} else if ev.answers != 0 || ev.dispatches != 0 {
		return {}, .Indeterminate
	}
	return out, .Ok
}

// The structural page and full-key replay must agree on the recorded Boolean,
// revision and dispatch count at the same confirmed head.
@(private)
permission_confirm_answer :: proc(s: Topic_Permission_Scope, ev: Task_Evidence) -> bool {
	after := s.park - 1
	park := false
	answers, dispatches := 0, 0
	for {
		page, read := session_events(s.root, s.run_id, after, SESSION_EVENTS_MAX_LIMIT)
		if read != .None || page.head_revision != ev.head_revision || page.next_after <= after {return false}
		for row in page.rows[:page.count] {
			if !row.has_key || row.serial != ev.key.ticket.serial {continue}
			if row.revision == s.park && row.kind == .Park && row.attempt == ev.key.attempt {
				park = true
				continue
			}
			if !park {continue}
			#partial switch row.kind {
			case .Answer_True, .Answer_False:
				if row.attempt != ev.key.attempt || row.revision != ev.answer_revision ||
				   (row.kind == .Answer_True) != ev.answer_value {return false}
				answers += 1
			case .Dispatch:
				if answers != 1 || row.revision != ev.dispatch_revision ||
				   row.attempt != ev.dispatch_key.attempt {return false}
				dispatches += 1
			}
		}
		if !page.has_more {return park && answers == ev.answers && dispatches == ev.dispatches}
		after = page.next_after
	}
}
