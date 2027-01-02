#+build darwin
package researchstore

import rs ".."
import "core:fmt"
import "core:time"

@(private)
CONTROL_SCHEMA := [?]cstring{
	"CREATE TABLE attempts (id BLOB NOT NULL CHECK(length(id)=36), owner INTEGER NOT NULL CHECK(owner<>0), thread BLOB NOT NULL CHECK(length(thread)=36), topic BLOB NOT NULL CHECK(length(topic) BETWEEN 1 AND 70), revision INTEGER NOT NULL CHECK(revision>=0), creating INTEGER NOT NULL CHECK(creating IN (0,1)), input BLOB NOT NULL CHECK(length(input)=74), run_key BLOB NOT NULL CHECK(length(run_key)<=178), started INTEGER NOT NULL CHECK(started>0), expires INTEGER NOT NULL CHECK(expires>started), state INTEGER NOT NULL CHECK(state BETWEEN 1 AND 5), cancel BLOB NOT NULL CHECK(length(cancel)=CASE WHEN state=3 THEN 36 ELSE 0 END), bot_seq INTEGER CHECK((state=2 AND bot_seq IS NOT NULL AND bot_seq>=0) OR (state<>2 AND bot_seq IS NULL)), PRIMARY KEY(id), UNIQUE(owner,thread,bot_seq)) STRICT",
	"CREATE TABLE removals (owner INTEGER NOT NULL CHECK(owner<>0), thread BLOB NOT NULL CHECK(length(thread)=36), revision INTEGER NOT NULL CHECK(revision>=0), receipt BLOB NOT NULL CHECK(length(receipt)=36), PRIMARY KEY(owner,thread)) STRICT",
}

@(private)
THREAD_VISIBLE :: " AND NOT EXISTS(SELECT 1 FROM removals r WHERE r.owner=threads.owner AND r.thread=threads.id)"

LEASE_MS :: 4_020_000 // Three 120s answer rounds, two 1800s drones, and 60s.

@(private)
attempt_now :: proc() -> i64 {
	when ODIN_TEST {
		if attempt_clock != nil {return attempt_clock()}
	}
	return time.to_unix_nanoseconds(time.now()) / i64(time.Millisecond)
}

when ODIN_TEST {
	@(private, thread_local) attempt_clock: proc() -> i64
}

@(private)
attempt_id_exists :: proc(c: ^Conn, id: string) -> (found: bool, err: Error) {
	stmt := prepare(c.db, "SELECT 1 FROM attempts WHERE id=?1", id) or_return
	defer finish(stmt)
	return step(stmt)
}

@(private)
attempt_expire :: proc(c: ^Conn, owner: u64, ref: string, now: i64, target := "") -> Error {
	selection :: "a.owner=?1 AND a.thread=?2 AND a.expires<=?3 AND (length(?4)=0 OR a.id=?4)"
	exec(c.db, "UPDATE attempts AS a SET state=4 WHERE a.state=1 AND " + selection,
		owner_key(owner), ref, now, target) or_return
	return exec(c.db, "UPDATE requests SET state=3 WHERE owner=?1 AND op=0 AND state=1 AND EXISTS(" +
		"SELECT 1 FROM attempts a WHERE a.id=requests.id AND a.owner=requests.owner AND a.input=requests.input " +
		"AND a.state=4 AND " + selection + ")", owner_key(owner), ref, now, target)
}

// Registration and its Pending receipt are atomic. Competing continuations
// may register at the same revision, and publication serializes their writes.
begin_attempt :: proc(root: string, q: Request, ref: rs.Thread_Ref, topic: string, revision: u64,
                      creating: bool, run_key: string) -> Error {
	if q.owner == 0 || q.op != .Ask || revision > u64(max(i64)) || len(q.input) != 74 ||
	   (run_key != "" && !rs.run_key_valid(run_key)) {return .Invalid}
	if _, ok := rs.thread_ref_parse(q.id); !ok {return .Invalid}
	r := ref
	thread := ref_text(&r)
	if _, ok := rs.thread_ref_parse(thread); !ok {return .Invalid}
	normal, topic_ok := rs.topic_normalize(topic)
	if !topic_ok || string(normal.bytes[:normal.n]) != topic {return .Invalid}
	c := open_conn(root, true, true) or_return
	defer close_conn(&c)
	now := attempt_now()
	if now <= 0 || now > max(i64) - LEASE_MS {return .Invalid}
	attempt_expire(&c, q.owner, thread, now) or_return
	if creating {
		if revision != 0 {return .Invalid}
		stmt := prepare(c.db, "SELECT 1 FROM threads WHERE owner=?1 AND id=?2", owner_key(q.owner), thread) or_return
		defer finish(stmt)
		if step(stmt) or_return {return .Conflict}
	} else {
		t := read_thread(&c, q.owner, thread, context.temp_allocator) or_return
		if t.topic != topic || t.revision != revision || t.status != .Open ||
		   t.pending || t.failed || t.note_id != 0 {return .Conflict}
	}
	insert_request(&c, q) or_return
	exec(c.db, "INSERT INTO attempts VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,1,?11,NULL)",
		q.id, owner_key(q.owner), thread, topic, i64(revision), i64(creating), q.input, run_key, now, now+LEASE_MS, "") or_return
	return commit(&c)
}

@(private)
attempt_state_row :: proc(stmt: rawptr, now: i64, publication := false) -> (out: rs.Attempt_State, err: Error) {
	if !(step(stmt) or_return) {return .Missing, .None}
	state := col_int(stmt, 0) or_return
	start := col_int(stmt, 1) or_return
	expiry := col_int(stmt, 2) or_return
	if state < 1 || state > 5 {return .Missing, .Corrupt}
	decided := publication ? rs.attempt_publication(rs.Attempt_State(state), true, start, expiry, now) :
		rs.attempt_decide(rs.Attempt_State(state), true, start, expiry, now)
	switch decided {
	case .Proceed: return .Live, .None
	case .Expire: return .Expired, .None
	case .Settled: return rs.Attempt_State(state), .None
	case .Refused: return .Missing, .Conflict
	}
	return .Missing, .Corrupt
}

// A fresh short-timeout observation for the process waiting on the adapter.
poll_attempt :: proc(root: string, q: Request, ref: rs.Thread_Ref) -> (out: rs.Attempt_State, err: Error) {
	r := ref
	c := open_conn(root, false, false, 50) or_return
	defer close_conn(&c)
	if c.version != SCHEMA_VERSION {return .Missing, .Conflict}
	stmt := prepare(c.db, "SELECT a.state,a.started,a.expires FROM attempts a JOIN requests q ON q.id=a.id " +
		"AND q.owner=a.owner AND q.input=a.input AND q.op=0 AND q.state=CASE a.state WHEN 1 THEN 1 WHEN 2 THEN 2 ELSE 3 END " +
		"WHERE a.id=?1 AND a.owner=?2 AND a.thread=?3 AND a.input=?4", q.id, owner_key(q.owner), ref_text(&r), q.input) or_return
	defer finish(stmt)
	return attempt_state_row(stmt, attempt_now())
}

@(private)
require_live_attempt :: proc(c: ^Conn, q: Request, ref: string, a: Ask_Commit, now: i64) -> Error {
	if c.version != SCHEMA_VERSION || a.revision > u64(max(i64)) {return .Conflict}
	key: string
	if len(a.cited) == 1 && rs.run_key_valid(a.cited[0]) {key = a.cited[0]}
	if key == "" {
		for citation in a.cited {
			if _, _, ok := rs.doc_key_parse(citation); !ok {return .Invalid}
		}
	} else if len(a.drones) != 0 {return .Invalid}
	stmt := prepare(c.db, "SELECT a.state,a.started,a.expires FROM attempts a JOIN requests q ON q.id=a.id AND q.owner=a.owner " +
		"AND q.input=a.input AND q.op=0 AND q.state=CASE a.state WHEN 1 THEN 1 WHEN 2 THEN 2 ELSE 3 END " +
		"WHERE a.id=?1 AND a.owner=?2 AND a.thread=?3 AND a.input=?4 AND a.topic=?5 AND a.revision=?6 AND a.creating=?7 AND a.run_key=?8",
		q.id, owner_key(q.owner), ref, q.input, a.topic, i64(a.revision), i64(a.create), key) or_return
	defer finish(stmt)
	state := attempt_state_row(stmt, now, true) or_return
	#partial switch state {
	case .Live: return .None
	case .Cancelled: return .Cancelled
	case .Expired: return .Expired
	}
	return .Conflict
}

@(private)
publish_attempt :: proc(c: ^Conn, id: string, seq: i64) -> Error {
	return settle(c, "UPDATE attempts SET state=2,bot_seq=?2 WHERE id=?1 AND state=1 RETURNING 1", id, seq)
}

@(private)
fail_pending :: proc(c: ^Conn, q: Request) -> Error {
	return settle(c, "UPDATE requests SET state=3 WHERE id=?1 AND owner=?2 AND op=0 AND input=?3 AND state=1 RETURNING 1",
		q.id, owner_key(q.owner), q.input)
}

fail_attempt :: proc(root: string, q: Request, ref: rs.Thread_Ref) -> Error {
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	now := attempt_now()
	settle(&c, "UPDATE attempts SET state=CASE WHEN expires<=?5 THEN 4 ELSE 5 END " +
		"WHERE id=?1 AND owner=?2 AND thread=?3 AND input=?4 AND state=1 RETURNING 1",
		q.id, owner_key(q.owner), ref_text(&r), q.input, now) or_return
	fail_pending(&c, q) or_return
	return commit(&c)
}

@(private)
validate_run_citation :: proc(c: ^Conn, owner: u64, ref: string, seq: i64, cited: []string, run_cited: bool) -> Error {
	stmt := prepare(c.db, "SELECT a.run_key,q.id FROM attempts a LEFT JOIN requests q ON q.id=a.id AND q.owner=a.owner " +
		"AND q.input=a.input AND q.op=0 AND q.state=2 AND q.thread=a.thread " +
		"WHERE a.owner=?1 AND a.thread=?2 AND a.bot_seq=?3 AND a.state=2", owner_key(owner), ref, seq) or_return
	defer finish(stmt)
	if !(step(stmt) or_return) {return run_cited ? .Corrupt : .None}
	stored: [rs.RUN_KEY_BYTES]u8
	if sqlite3_column_type(stmt, 0) != 4 {return .Corrupt}
	if sqlite3_column_bytes(stmt, 0) == 0 {
		if run_cited {return .Corrupt}
	} else {
		n := page_copy_blob(stmt, 0, stored[:]) or_return
		if sqlite3_column_type(stmt, 1) != 4 || !run_cited || cited[0] != string(stored[:n]) {return .Corrupt}
	}
	return (step(stmt) or_return) ? .Corrupt : .None
}

Pending_List :: struct {
	items: [100]rs.Thread_Ref,
	count: int,
}

pending_attempts :: proc(root: string, owner: u64, ref: rs.Thread_Ref, after: Maybe(rs.Thread_Ref)) -> (out: Pending_List, err: Error) {
	r := ref
	bound, has_bound := after.?
	lower := has_bound ? ref_text(&bound) : ""
	thread := ref_text(&r)
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	_ = read_thread(&c, owner, thread, context.temp_allocator) or_return
	if c.version == 1 {return {}, .None}
	now := attempt_now()
	stmt := prepare(c.db, "SELECT a.id FROM attempts a JOIN requests q ON q.id=a.id AND q.owner=a.owner AND q.input=a.input AND q.op=0 AND q.state=1 " +
		"WHERE a.owner=?1 AND a.thread=?2 AND a.id>?3 AND a.state=1 AND a.started<=?4 AND a.expires>?4 ORDER BY a.id LIMIT 100",
		owner_key(owner), thread, lower, now) or_return
	defer finish(stmt)
	rows: Pending_List
	for step(stmt) or_return {
		if rows.count >= len(rows.items) {return {}, .Corrupt}
		bytes: [rs.REF_BYTES]u8
		n := page_copy_blob(stmt, 0, bytes[:]) or_return
		id, ok := rs.thread_ref_parse(string(bytes[:n]))
		if !ok {return {}, .Corrupt}
		rows.items[rows.count] = id
		rows.count += 1
	}
	return rows, .None
}

@(private)
decision_json :: proc(buf: []u8, op: Operation, thread, attempt: string, revision: i64) -> string {
	if op == .Cancel {
		return fmt.bprintf(buf, `{{"thread_ref":"%s","attempt":"%s","revision":%d,"outcome":"cancelled"}}`, thread, attempt, revision)
	}
	return fmt.bprintf(buf, `{{"thread_ref":"%s","revision":%d,"outcome":"removed"}}`, thread, revision)
}

// Receipt input commits to the target and the winning revision. A lookup
// returns a decision only if its retaining row still matches the receipt.
@(private)
control_receipt_valid :: proc(c: ^Conn, id: string, owner: i64, op: Operation) -> Error {
	cancel_sql :: "SELECT a.thread,a.id,a.revision,q.thread,q.input,q.json,q.body FROM attempts a JOIN requests q ON q.id=a.cancel AND q.owner=a.owner AND q.op=3 AND q.state=2 " +
		"JOIN requests ask ON ask.id=a.id AND ask.owner=a.owner AND ask.op=0 AND ask.input=a.input AND ask.state=3 " +
		"WHERE a.cancel=?1 AND a.owner=?2 AND a.state=3"
	remove_sql :: "SELECT r.thread,CAST('' AS BLOB),r.revision,q.thread,q.input,q.json,q.body FROM removals r JOIN requests q ON q.id=r.receipt AND q.owner=r.owner AND q.op=4 AND q.state=2 " +
		"JOIN threads t ON t.owner=r.owner AND t.id=r.thread AND t.revision=r.revision WHERE r.receipt=?1 AND r.owner=?2"
	stmt := prepare(c.db, op == .Cancel ? cancel_sql : remove_sql, id, owner) or_return
	defer finish(stmt)
	if !(step(stmt) or_return) {return .Corrupt}
	thread := col_text(stmt, 0, context.temp_allocator) or_return
	attempt := col_text(stmt, 1, context.temp_allocator) or_return
	revision := col_int(stmt, 2) or_return
	recorded := col_text(stmt, 3, context.temp_allocator) or_return
	input := col_text(stmt, 4, context.temp_allocator) or_return
	json := col_text(stmt, 5, context.temp_allocator) or_return
	body := col_text(stmt, 6, context.temp_allocator) or_return
	if _, ok := rs.thread_ref_parse(thread); !ok {return .Corrupt}
	if op == .Cancel {
		if _, ok := rs.thread_ref_parse(attempt); !ok {return .Corrupt}
	}
	scratch: [256]u8
	want := decision_json(scratch[:], op, thread, attempt, revision)
	if thread != recorded || revision < 0 || input != want || json != want || body != "" || (step(stmt) or_return) {return .Corrupt}
	return .None
}

@(private)
control_identity :: proc(id: string, owner: u64, ref: string) -> bool {
	_, id_ok := rs.thread_ref_parse(id)
	_, ref_ok := rs.thread_ref_parse(ref)
	return owner != 0 && id_ok && ref_ok
}

cancel_attempt :: proc(root: string, owner: u64, ref, attempt, receipt_id: rs.Thread_Ref) -> (out: rs.Thread_Ref, err: Error) {
	r, target, candidate := ref, attempt, receipt_id
	thread, attempt_id := ref_text(&r), ref_text(&target)
	if !control_identity(ref_text(&candidate), owner, thread) {return {}, .Invalid}
	if _, ok := rs.thread_ref_parse(attempt_id); !ok {return {}, .Invalid}
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	now := attempt_now()
	revision: i64
	input: string
	{
		stmt := prepare(c.db, "SELECT a.state,a.started,a.expires,a.revision,a.input,a.cancel FROM attempts a JOIN requests q ON q.id=a.id " +
			"AND q.owner=a.owner AND q.op=0 AND q.input=a.input AND q.state=CASE a.state WHEN 1 THEN 1 WHEN 2 THEN 2 ELSE 3 END " +
			"WHERE a.id=?1 AND a.owner=?2 AND a.thread=?3", attempt_id, owner_key(owner), thread) or_return
		defer finish(stmt)
		state := attempt_state_row(stmt, now) or_return
		#partial switch state {
		case .Missing: return {}, .Not_Found
		case .Cancelled:
			prior := col_text(stmt, 5, context.temp_allocator) or_return
			parsed, ok := rs.thread_ref_parse(prior)
			if !ok {return {}, .Corrupt}
			control_receipt_valid(&c, prior, owner_key(owner), .Cancel) or_return
			return parsed, .None
		case .Expired:
			finish(stmt)
			stmt = nil
			attempt_expire(&c, owner, thread, now, attempt_id) or_return
			commit(&c) or_return
			return {}, .Expired
		case .Live:
		case: return {}, .Conflict
		}
		revision = col_int(stmt, 3) or_return
		input = col_text(stmt, 4, context.temp_allocator) or_return
	}
	buf: [256]u8
	body := decision_json(buf[:], .Cancel, thread, attempt_id, revision)
	receipt := Request{id = ref_text(&candidate), owner = owner, op = .Cancel, input = body}
	fail_pending(&c, {id = attempt_id, owner = owner, op = .Ask, input = input}) or_return
	settle(&c, "UPDATE attempts SET state=3,cancel=?2 WHERE id=?1 AND state=1 RETURNING 1", attempt_id, receipt.id) or_return
	insert_request(&c, receipt) or_return
	request_done(&c, receipt, thread, {json = body}) or_return
	commit(&c) or_return
	return candidate, .None
}

remove_thread :: proc(root: string, owner: u64, ref, receipt_id: rs.Thread_Ref) -> (out: rs.Thread_Ref, err: Error) {
	r, candidate := ref, receipt_id
	thread := ref_text(&r)
	if !control_identity(ref_text(&candidate), owner, thread) {return {}, .Invalid}
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	{
		stmt := prepare(c.db, "SELECT receipt FROM removals WHERE owner=?1 AND thread=?2", owner_key(owner), thread) or_return
		defer finish(stmt)
		if step(stmt) or_return {
			prior := col_text(stmt, 0, context.temp_allocator) or_return
			id, ok := rs.thread_ref_parse(prior)
			if !ok {return {}, .Corrupt}
			control_receipt_valid(&c, prior, owner_key(owner), .Remove) or_return
			return id, .None
		}
	}
	t := read_thread(&c, owner, thread, context.temp_allocator) or_return
	now := attempt_now()
	if now <= 0 {return {}, .Invalid}
	active: bool
	attempt_expire(&c, owner, thread, now) or_return
	{
		stmt := prepare(c.db, "SELECT 1 FROM attempts WHERE owner=?1 AND thread=?2 AND state=1 LIMIT 1", owner_key(owner), thread) or_return
		defer finish(stmt)
		active = step(stmt) or_return
	}
	if !rs.conversation_removable(rs.conversation_visible(true, false), t.pending, active) {
		commit(&c) or_return
		return {}, .Conflict
	}
	turns := read_turns(&c, owner, thread, context.allocator) or_return
	turns_release(turns, context.allocator)
	buf: [256]u8
	body := decision_json(buf[:], .Remove, thread, "", i64(t.revision))
	q := Request{id = ref_text(&candidate), owner = owner, op = .Remove, input = body}
	insert_request(&c, q) or_return
	exec(c.db, "INSERT INTO removals VALUES(?1,?2,?3,?4)", owner_key(owner), thread, i64(t.revision), q.id) or_return
	request_done(&c, q, thread, {json = body}) or_return
	commit(&c) or_return
	return candidate, .None
}
