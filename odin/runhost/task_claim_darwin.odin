#+build darwin
package runhost

// Claim, heartbeat, settlement and exact receipt replay of one sealed task
// packet (docs/migration/noko-task-claim-and-settlement.md). The comparisons are
// those of odin/taskattempt. Every write holds the run root owner and one
// immediate transaction. No operation answers, launches or resumes a run.

import st "../runstore"
import ta "../taskattempt"
import th "../taskhandover"
import "core:mem"
import "core:time"

// The operator's expectation of one claim. Strings are borrowed for one call.
Task_Claim :: struct {
	device, inode:                                  u64,
	expected_version, revision, generation, fence:  u64,
	handover, source_attempt, source_session:       string,
	digest:                                         string,
	actor, host, attempt, session, decision:        string,
	traits:                                         []string,
	verifier:                                       [32]u8,
}

// One later call. fence is the original lease fence.
Task_Bound :: struct {
	device, inode:               u64,
	expected_version, revision:  u64,
	actor, host, attempt, session: string,
	generation, fence:           u64,
	credential:                  [32]u8,
}

Task_Settlement :: struct {
	receipt_only: bool,
	decision:     string,
	evidence:     ta.Evidence,
	payload:      [32]u8,
}

// A committed disposition. All members are copies.
Task_Lease :: struct {
	handover, attempt, session, host, resume:     Task_Text,
	digest:                                       [64]u8,
	presence:                                     bool,
	generation, fence, revision, version, expiry: u64,
}

@(private)
task_now_ms :: proc() -> u64 {
	return u64(time.to_unix_nanoseconds(time.now()) / 1_000_000)
}

// The operator grant must name the very directory that was opened.
@(private)
task_same_store :: proc(s: ^Task_Session, device, inode: u64) -> bool {
	return u32(device) == u32(s.device) && inode == s.inode
}

@(private)
task_sealed_row :: proc(s: ^Task_Session, topic, task: string, generation: u64, a: mem.Allocator, out: ^Task_Row) -> Task_Code {
	rows, rerr := make([]Task_Row, TASK_ROW_LIMIT, a)
	if rerr != nil {return .Internal}
	defer delete(rows, a)
	n, loaded := task_load(s.store.db, topic, rows)
	if !loaded {return .Internal}
	for &row in rows[:n] {
		if task_text(&row.task) == task && row.generation == generation && row.phase == .Sealed {
			out^ = row
			return .None
		}
	}
	return .Conflict
}

@(private)
task_lease_of :: proc(sealed: ^Task_Sealed, successor: ^Task_Successor, head: Task_Head) -> Task_Lease {
	return {
		handover = sealed.handover, attempt = successor.attempt, session = successor.session,
		host = successor.host, resume = sealed.resume, digest = sealed.digest, presence = sealed.presence,
		generation = successor.generation, fence = successor.fence, revision = head.revision,
		version = head.version, expiry = successor.expiry_ms,
	}
}

@(private)
task_covers :: proc(traits: []string, presence: bool) -> bool {
	return th.traits_match(true, traits, presence)
}

@(private)
task_claim_once :: proc(root, topic, task: string, c: Task_Claim, a: mem.Allocator) -> (lease: Task_Lease, code: Task_Code, uncertain: bool) {
	if !task_enrolled(root) {return {}, .Not_Found, false}
	s: Task_Session
	defer task_session_close(&s)
	if opened := task_session_open(&s, root, .Write); opened != .None {return {}, opened, false}
	if !task_same_store(&s, c.device, c.inode) {return {}, .Conflict, false}
	head, found, read := task_load_head(s.store.db, topic, task)
	if !read {return {}, .Internal, false}
	if !found {return {}, .Not_Found, false}
	row: Task_Row
	if got := task_sealed_row(&s, topic, task, head.source_generation, a, &row); got != .None {return {}, got, false}
	_, spent, spent_read := task_load_successor(s.store.db, topic, task, row.generation + 1)
	if !spent_read {return {}, .Internal, false}
	sealed, vcode := task_verify_sealed(s.store.db, root, &row, !spent, a)
	if vcode != .None {return {}, vcode, false}
	ev, why := task_evidence(root, row.run_id, row.park_revision, a)
	if why != .None {return {}, task_evidence_code(why), false}
	if !task_covers(c.traits, sealed.presence) {return {}, .Unauthorized, false}

	// An unanswered input question cannot be taken over.
	live := task_live(&s, &row, &ev)
	stored := task_stored_row(&s, &row)
	run_buf: [20]u8
	matches := th.live_ok(live) && th.fence_matches(stored.fence, live.fence) && !sealed.needs_answer &&
		c.handover == task_text(&sealed.handover) && c.source_attempt == task_text(&sealed.question_id) &&
		c.source_session == task_u64_text(row.run_id, &run_buf) && c.digest == string(sealed.digest[:]) &&
		c.generation == row.generation && c.fence == head.fence
	decided := ta.claim_decide(ta.Claim_Facts{
		version = head.version, expected_version = c.expected_version,
		revision = head.revision, expected_revision = c.revision,
		waiting = row.phase == .Sealed, source_ok = matches, consumed = spent,
		generation = row.generation, fence = head.fence, now = task_now_ms(),
	})
	if decided.reason != .None {return {}, .Conflict, false}
	// Capacity of the successor is reserved before any write.
	if decided.generation > th.MAX_GENERATIONS {return {}, .Conflict, false}

	verifier := c.verifier
	now := decided.expiry - ta.TTL_MS
	if !task_write(
		s.store.db,
		"INSERT INTO successors(topic,task,generation,source_generation,handover_id,attempt,session,decision,actor,host,phase,authorized_ms,expiry_ms,verifier,lease_fence,fence,settle_decision,payload,receipt_verifier,receipt_revision,settled_ms) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,1,?11,?12,?13,?14,?14,'',x'',x'',0,0)",
		[]Task_Arg{topic, task, i64(decided.generation), i64(row.generation), c.handover, c.attempt, c.session, c.decision, c.actor, c.host, i64(now), i64(decided.expiry), verifier[:], i64(decided.fence)},
		1,
	) {
		return {}, .Conflict, false
	}
	advanced, ok := task_advance(&s, topic, task, 4, 1)
	if !ok || advanced.fence != decided.fence {return {}, .Conflict, false}
	successor, inserted, loaded := task_load_successor(s.store.db, topic, task, decided.generation)
	if !loaded || !inserted {return {}, .Internal, false}
	lease = task_lease_of(&sealed, &successor, advanced)
	if committed := task_session_commit(&s); committed != .None {return lease, committed, true}
	return lease, .None, false
}

// Consumes the latest seal once. An uncertain commit is resolved by reading the
// unique attempt identity. The claim is never sent twice.
task_claim :: proc(root, topic, task: string, c: Task_Claim, a: mem.Allocator) -> (lease: Task_Lease, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || !th.handover_id_ok(c.handover) || len(c.traits) > th.MAX_TRAITS {return {}, .Invalid_Input}
	uncertain: bool
	lease, code, uncertain = task_claim_once(root, topic, task, c, a)
	if code == .None {return lease, .None}
	if uncertain {
		r: Task_Reader
		defer task_reader_close(&r)
		if task_reader_open(&r, root) == .None && !r.store.pristine {
			stored, found, read := task_load_successor(r.store.db, topic, task, 0, c.attempt)
			if read && found && stored.verifier == c.verifier {return lease, .None}
		}
	}
	return {}, code
}

// Opens the writing session and finds the successor of one later call.
@(private)
task_bound_open :: proc(s: ^Task_Session, root, topic, task: string, b: Task_Bound) -> (head: Task_Head, successor: Task_Successor, code: Task_Code) {
	if !th.topic_ok(topic) || !th.task_id_ok(task) || b.attempt == "" {return {}, {}, .Invalid_Input}
	if !task_enrolled(root) {return {}, {}, .Not_Found}
	if opened := task_session_open(s, root, .Write); opened != .None {return {}, {}, opened}
	if !task_same_store(s, b.device, b.inode) {return {}, {}, .Conflict}
	found, read: bool
	head, found, read = task_load_head(s.store.db, topic, task)
	if !read {return {}, {}, .Internal}
	if !found {return {}, {}, .Not_Found}
	successor, found, read = task_load_successor(s.store.db, topic, task, 0, b.attempt)
	if !read {return {}, {}, .Internal}
	if !found {return {}, {}, .Unauthorized}
	return head, successor, .None
}

@(private)
task_binding_equal :: proc(successor: ^Task_Successor, b: Task_Bound) -> bool {
	return b.actor == task_text(&successor.actor) && b.host == task_text(&successor.host) &&
		b.attempt == task_text(&successor.attempt) && b.session == task_text(&successor.session) &&
		b.generation == successor.generation && b.fence == successor.lease_fence
}

// The facts of a fresh call. running needs the same confirmed pause.
@(private)
task_live_facts :: proc(s: ^Task_Session, root, topic, task: string, head: Task_Head, successor: ^Task_Successor, b: Task_Bound, a: mem.Allocator) -> (f: ta.Live_Facts, sealed: Task_Sealed, ev: Task_Evidence, code: Task_Code) {
	row: Task_Row
	if got := task_sealed_row(s, topic, task, successor.generation - 1, a, &row); got != .None {return {}, {}, {}, .Internal}
	sealed, code = task_verify_sealed(s.store.db, root, &row, false, a)
	if code != .None {return}
	why: st.Reason
	ev, why = task_evidence(root, row.run_id, row.park_revision, a)
	if why != .None {return {}, {}, {}, task_evidence_code(why)}
	live := task_live(s, &row, &ev)
	stored := task_stored_row(s, &row)
	credential := b.credential
	f = ta.Live_Facts{
		version = head.version, expected_version = b.expected_version,
		revision = head.revision, expected_revision = b.revision,
		bound = task_binding_equal(successor, b), leased = successor.phase == 1,
		credential = ta.digest_equal(successor.verifier, credential),
		running = head.source_generation + 1 == successor.generation && th.fence_matches(stored.fence, live.fence) && !live.terminal && !live.stopped,
		now = task_now_ms(), expiry = successor.expiry_ms,
	}
	return f, sealed, ev, .None
}

@(private)
task_reason_code :: proc(r: ta.Reason) -> Task_Code {
	#partial switch r {
	case .None: return .None
	case .Foreign_Binding, .Bad_Credential: return .Unauthorized
	case .Bad_Evidence: return .Invalid_Input
	}
	return .Conflict
}

// Renews the live lease. It preserves generation, token and fence.
task_beat :: proc(root, topic, task: string, b: Task_Bound, a: mem.Allocator) -> (lease: Task_Lease, code: Task_Code) {
	s: Task_Session
	defer task_session_close(&s)
	head, successor, opened := task_bound_open(&s, root, topic, task, b)
	if opened != .None {return {}, opened}
	facts, sealed, _, got := task_live_facts(&s, root, topic, task, head, &successor, b, a)
	if got != .None {return {}, got}
	beat := ta.beat_decide(facts)
	if beat.reason != .None {return {}, task_reason_code(beat.reason)}
	if beat.changed {
		if !task_write(
			s.store.db,
			"UPDATE successors SET expiry_ms=?1 WHERE topic=?2 AND task=?3 AND generation=?4 AND phase=1",
			[]Task_Arg{i64(beat.expiry), topic, task, i64(successor.generation)},
			1,
		) {
			return {}, .Conflict
		}
		advanced, ok := task_advance(&s, topic, task, 0, 0)
		if !ok {return {}, .Conflict}
		head, successor.expiry_ms = advanced, beat.expiry
	}
	lease = task_lease_of(&sealed, &successor, head)
	if committed := task_session_commit(&s); committed != .None {return {}, committed}
	return lease, .None
}

// An authenticated exact retry reads the stored receipt. It is checked before
// the write version, the live lease and any evidence, and it writes nothing.
@(private)
task_replay :: proc(s: ^Task_Session, root, topic, task: string, head: Task_Head, successor: ^Task_Successor, b: Task_Bound, report: ^Task_Settlement, a: mem.Allocator) -> (lease: Task_Lease, code: Task_Code) {
	// The original settle grant names the revision before the commit. A
	// receipt grant names the committed one.
	revision := successor.receipt_revision
	if !report.receipt_only && revision > 0 {revision -= 1}
	credential, payload := b.credential, report.payload
	reason := ta.retry_decide(ta.Retry_Facts{
		revision = revision, expected_revision = b.revision,
		complete = successor.phase == 2 && successor.fence == successor.lease_fence + 1 && head.fence >= successor.fence,
		bound = task_binding_equal(successor, b),
		credential = ta.digest_equal(successor.receipt_verifier, credential),
		payload = ta.digest_equal(successor.payload, payload),
		now = task_now_ms(), expiry = successor.expiry_ms,
	})
	if reason != .None {return {}, task_reason_code(reason)}
	row: Task_Row
	if got := task_sealed_row(s, topic, task, successor.generation - 1, a, &row); got != .None {return {}, .Internal}
	lease = {
		handover = successor.handover, attempt = successor.attempt, session = successor.session,
		host = successor.host, generation = successor.generation, fence = successor.fence,
		revision = successor.receipt_revision, version = head.version, expiry = successor.expiry_ms,
	}
	return lease, .None
}

// Commits succeeded, accept, done and one receipt together, or replays them.
task_settle :: proc(root, topic, task: string, b: Task_Bound, report: ^Task_Settlement, a: mem.Allocator) -> (lease: Task_Lease, code: Task_Code) {
	s: Task_Session
	defer task_session_close(&s)
	head, successor, opened := task_bound_open(&s, root, topic, task, b)
	if opened != .None {return {}, opened}
	if successor.phase == 2 {return task_replay(&s, root, topic, task, head, &successor, b, report, a)}
	// A receipt grant never settles.
	if report.receipt_only {return {}, .Conflict}
	facts, sealed, ev, got := task_live_facts(&s, root, topic, task, head, &successor, b, a)
	if got != .None {return {}, got}

	// The frozen contract comes from the verified source, never from the report.
	revision_hex: [64]u8
	_ = th.hex_encode(revision_hex[:], ev.revision[:])
	run_buf: [20]u8
	row: Task_Row
	if read := task_sealed_row(&s, topic, task, successor.generation - 1, a, &row); read != .None {return {}, .Internal}
	workflow, w_ok := ta.text_make(string(revision_hex[:]))
	resume, r_ok := ta.text_make(task_text(&sealed.resume))
	prior, p_ok := ta.text_make(task_u64_text(row.run_id, &run_buf))
	session, s_ok := ta.text_make(task_text(&successor.session))
	if !w_ok || !r_ok || !p_ok || !s_ok {return {}, .Internal}
	record: ta.Record
	record.session, record.authorized_ms = session, successor.authorized_ms
	record.source.workflow, record.source.resume_step = workflow, resume
	record.source.required.n, record.source.required.at[0] = 1, resume
	record.source.prior.n, record.source.prior.at[0] = 1, prior

	evidence := report.evidence
	settle := ta.settle_decide(facts, ta.evidence_ok(&record, &evidence), successor.lease_fence)
	if settle.reason != .None {return {}, task_reason_code(settle.reason)}
	payload := report.payload
	if !task_write(
		s.store.db,
		"UPDATE successors SET phase=2,fence=?1,settle_decision=?2,payload=?3,receipt_verifier=verifier,verifier=x'',receipt_revision=5,settled_ms=?4 WHERE topic=?5 AND task=?6 AND generation=?7 AND phase=1",
		[]Task_Arg{i64(settle.fence), report.decision, payload[:], i64(facts.now), topic, task, i64(successor.generation)},
		1,
	) {
		return {}, .Conflict
	}
	advanced, ok := task_advance(&s, topic, task, 5, 1)
	if !ok {return {}, .Conflict}
	successor.fence = settle.fence
	lease = task_lease_of(&sealed, &successor, advanced)
	if committed := task_session_commit(&s); committed != .None {return {}, committed}
	return lease, .None
}
