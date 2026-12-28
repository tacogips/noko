#+build darwin
package researchstore

import rs ".."
import sink "../../knowledgesink"
import "core:fmt"
import "core:mem"
import "core:strconv"

Handover_Phase :: sink.Phase

@(private)
SENDING :: "handover-sending-v1"

// A stable non-UUID key distinct from all ordinary invocation receipts.
// The returned key borrows buf.
handover_key :: proc(buf: []u8, owner: u64, ref: string) -> string {
	return fmt.bprintf(buf, "%s/%d/%s", sink.TAG, owner, ref)
}

@(private)
ordinary_handover_guard :: proc(c: ^Conn, owner: u64, ref: string) -> Error {
	digits: [80]u8
	key := handover_key(digits[:], owner, ref)
	{
		stmt := prepare(c.db, "SELECT 1 FROM requests WHERE id=?1", key) or_return
		defer finish(stmt)
		if step(stmt) or_return {return .Conflict}
	}
	// A damaged or missing marker cannot make a selected note look ordinary.
	// Only look for surviving invocation references on a claimed or archived thread.
	{
		stmt := prepare(c.db, "SELECT 1 FROM threads WHERE owner=?1 AND id=?2 AND " +
			"(note_id<>0 OR EXISTS(SELECT 1 FROM archive_intents WHERE owner=?1 AND thread=?2))",
			owner_key(owner), ref) or_return
		defer finish(stmt)
		if !(step(stmt) or_return) {return .None}
	}
	frame: sink.Frame
	if !sink.invocation_prefix(key, &frame) {return .Invalid}
	stmt := prepare(c.db, "SELECT 1 FROM requests WHERE owner=?1 AND op=?2 AND substr(input,1,?3)=?4 LIMIT 1",
		owner_key(owner), i64(Operation.Close), i64(frame.n), sink.view(&frame)) or_return
	defer finish(stmt)
	if step(stmt) or_return {return .Conflict}
	return .None
}

// Read the logical marker and ordinary intent in one database snapshot.
ordinary_archive :: proc(root: string, owner: u64, ref: rs.Thread_Ref) -> (intent: Archive_Intent, found: bool, err: Error) {
	r := ref
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, owner, ref_text(&r)) or_return
	return read_archive_intent(&c, owner, ref_text(&r))
}

@(private)
handover_open :: proc(root: string, bound: sink.Directory, write: bool) -> (Conn, Error) {
	c: Conn
	err := open_into(&c, root, write, false, bound = Page_Directory{bound.device, bound.inode})
	if err == .None && write && c.version != SCHEMA_VERSION {err = .Invalid}
	if err != .None {
		close_conn(&c)
		return {}, err
	}
	return c, .None
}

// An owned receipt whose input backs any decoded plan. Missing is a phase,
// never permission to adopt an existing archive.
handover_get :: proc(root: string, subject: sink.Subject, allocator: mem.Allocator) -> (receipt: Receipt, err: Error) {
	c := handover_open(root, subject.research, false) or_return
	digits: [80]u8
	found, why := read_receipt(&c, handover_key(digits[:], subject.owner, subject.ref), allocator)
	if c.version != SCHEMA_VERSION && found.status != .Missing {why = .Corrupt}
	if closed := close_conn_checked(&c); closed != .None {why = closed}
	if why != .None {
		receipt_release(&found, allocator)
		return {}, why
	}
	return found, .None
}

@(private)
handover_intent :: proc(p: sink.Plan, input: string) -> Archive_Intent {
	return {p.note, p.subject.knowledge.device, p.subject.knowledge.inode, sink.fingerprint(input)}
}

@(private)
handover_hook :: proc(c: ^Conn, s: sink.Subject) -> (note: u64, err: Error) {
	stmt := prepare(c.db, "SELECT note_id FROM close_hooks WHERE owner=?1 AND thread=?2", owner_key(s.owner), s.ref) or_return
	defer finish(stmt)
	if !(step(stmt) or_return) {return 0, .None}
	n := col_int(stmt, 0) or_return
	if n <= 0 {return 0, .Corrupt}
	return u64(n), .None
}

@(private)
Results :: struct {
	body: [20]u8,
	json, invocation: [192]u8,
	digest: [64]u8,
}

@(private)
handover_results :: proc(p: sink.Plan, key: string, buf: ^Results) -> (logical, invocation: Result) {
	body := strconv.write_uint(buf.body[:], p.note, 10)
	digest := rs.run_hex(p.digest, &buf.digest)
	logical = {fmt.bprintf(buf.json[:], `{{"note_id":"%s","digest":"%s"}}`, body, digest), body}
	invocation = {fmt.bprintf(buf.invocation[:], `{{"note_id":"%s","handover":"%s"}}`, body, key), body}
	return
}

@(private)
handover_matches :: proc(got: Receipt, q: Request) -> bool {
	return got.owner == q.owner && got.op == q.op && got.input == q.input
}

@(private)
handover_phase :: proc(c: ^Conn, q: Request, p: sink.Plan, allocator: mem.Allocator) -> (out: Handover_Phase, err: Error) {
	s := p.subject
	t := read_thread(c, s.owner, s.ref, allocator) or_return
	defer delete(t.topic, allocator)
	if t.topic != s.topic || t.failed {return .Missing, .Conflict}
	intent, found := read_archive_intent(c, s.owner, s.ref) or_return
	hook := handover_hook(c, s) or_return
	got := read_receipt(c, q.id, allocator) or_return
	defer receipt_release(&got, allocator)
	if got.status == .Missing {
		if t.status != .Open || t.closed_ms != 0 || t.revision != p.revision || hook != 0 ||
		   rs.claim_intent(t.note_id != 0, !found && !t.pending) != .Write {return .Missing, .Conflict}
		return .Missing, .None
	}
	if !handover_matches(got, q) {return .Missing, .Conflict}
	if got.status == .Pending {
		expected := handover_intent(p, q.input)
		if t.status != .Open || t.closed_ms != 0 || t.revision != p.revision || hook != 0 ||
		   rs.complete_intent(t.note_id, intent.note_id, expected.note_id, found && intent == expected) != .Write ||
		   got.thread != "" || got.body != "" {return .Missing, .Conflict}
		switch got.json {
		case "": return .Claimed, .None
		case SENDING: return .Sending, .None
		case: return .Missing, .Corrupt
		}
	}
	result_buf: Results
	logical, _ := handover_results(p, q.id, &result_buf)
	if rs.observe_receipt(got.status, handover_matches(got, q), false) != .Succeed ||
	   t.status != .Closed || t.closed_ms <= 0 || t.note_id != p.note || t.revision != p.revision + 2 ||
	   t.pending || found || hook != p.note || got.thread != s.ref ||
	   got.body != logical.body || got.json != logical.json {return .Missing, .Conflict}
	return .Done, .None
}

@(private)
Handover_Action :: enum u8 { Admit, Arm, Finish, Observe }

@(private)
handover_transaction :: proc(root: string, input: string, call: rs.Thread_Ref, action: Handover_Action,
                             now: i64, allocator: mem.Allocator) -> (out: Handover_Phase, err: Error) {
	p, ok := sink.plan_parse(input)
	if !ok {return .Missing, .Invalid}
	s := p.subject
	canonical, valid := rs.thread_ref_parse(s.ref)
	call_ref := call
	call_id := ref_text(&call_ref)
	_, call_valid := rs.thread_ref_parse(call_id)
	if !valid || ref_text(&canonical) != s.ref || !call_valid {return .Missing, .Invalid}
	key_buf: [80]u8
	key := handover_key(key_buf[:], s.owner, s.ref)
	frame: sink.Frame
	if !sink.invocation_frame(key, input, &frame) {return .Missing, .Invalid}
	logical := Request{key, s.owner, .Close, input}
	invocation := Request{call_id, s.owner, .Close, sink.view(&frame)}
	c := handover_open(root, s.research, action != .Observe) or_return
	phase, e := handover_apply(&c, logical, invocation, p, action, now, allocator)
	if closed := close_conn_checked(&c); closed != .None {return .Missing, closed}
	return phase, e
}

@(private)
handover_apply :: proc(c: ^Conn, logical, invocation: Request, p: sink.Plan, action: Handover_Action,
                      now: i64, allocator: mem.Allocator) -> (out: Handover_Phase, err: Error) {
	s := p.subject
	key, input, call_id := logical.id, logical.input, invocation.id
	phase := handover_phase(c, logical, p, allocator) or_return
	owner := owner_key(s.owner)
	if action == .Admit {
		if phase == .Missing {
			insert_request(c, logical) or_return
			intent := handover_intent(p, input)
			exec(c.db, "INSERT INTO archive_intents VALUES(?1,?2,?3,?4,?5,?6)", owner, s.ref,
				i64(intent.note_id), i64(intent.dir_dev), i64(intent.dir_ino), string(intent.digest[:])) or_return
			phase = .Claimed
		}
		insert_request(c, invocation) or_return
		commit(c) or_return
		return phase, .None
	}
	if phase == .Missing {return .Missing, .Conflict}
	got := read_receipt(c, call_id, allocator) or_return
	defer receipt_release(&got, allocator)
	if !handover_matches(got, invocation) {return .Missing, .Conflict}
	result_buf: Results
	logical_result, call_result := handover_results(p, key, &result_buf)
	if action == .Observe {
		if phase != .Done || rs.observe_receipt(got.status, true, false) != .Succeed ||
		   got.thread != s.ref || got.json != call_result.json || got.body != call_result.body {return .Missing, .Conflict}
		return phase, .None
	}
	if got.status != .Pending || got.thread != "" || got.json != "" || got.body != "" {return .Missing, .Conflict}
	if action == .Arm {
		if phase != .Claimed {return .Missing, .Conflict}
		settle(c, "UPDATE requests SET json=?2 WHERE id=?1 AND state=1 RETURNING 1", key, SENDING) or_return
		commit(c) or_return
		return .Sending, .None
	}
	if phase != .Done {
		if phase != .Sending || now <= 0 {return .Missing, .Conflict}
		exec(c.db, "UPDATE threads SET note_id=?3,status=1,closed_ms=?4,revision=revision+2 WHERE owner=?1 AND id=?2",
			owner, s.ref, i64(p.note), now) or_return
		exec(c.db, "DELETE FROM archive_intents WHERE owner=?1 AND thread=?2", owner, s.ref) or_return
		exec(c.db, "INSERT INTO close_hooks VALUES(?1,?2,?3)", owner, s.ref, i64(p.note)) or_return
		request_done(c, logical, s.ref, logical_result) or_return
	}
	request_done(c, invocation, s.ref, call_result) or_return
	commit(c) or_return
	return .Done, .None
}

handover_admit :: proc(root, input: string, call: rs.Thread_Ref, a: mem.Allocator) -> (out: Handover_Phase, err: Error) {
	return handover_transaction(root, input, call, .Admit, 0, a)
}

handover_arm :: proc(root, input: string, call: rs.Thread_Ref, a: mem.Allocator) -> Error {
	_, err := handover_transaction(root, input, call, .Arm, 0, a)
	return err
}

handover_finish :: proc(root, input: string, call: rs.Thread_Ref, now: i64, a: mem.Allocator) -> Error {
	_, err := handover_transaction(root, input, call, .Finish, now, a)
	return err
}

handover_observe :: proc(root, input: string, call: rs.Thread_Ref, a: mem.Allocator) -> Error {
	_, err := handover_transaction(root, input, call, .Observe, 0, a)
	return err
}
