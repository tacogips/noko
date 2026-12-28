#+build darwin
// Owner scoped persistence of research threads, intents, links, hand-backs and
// receipts in one private database. Every call opens, uses one transaction and
// closes, except an append to a stored thread, which sizes it in a read
// transaction before its write transaction. No database handle leaves this
// package. Inputs are borrowed through return. Returned values are owned by the
// caller's allocator.
package researchstore

import rs ".."
import "core:mem"
import "core:strings"

@(private)
SCHEMA := [7]cstring{
	"CREATE TABLE threads (owner INTEGER NOT NULL, id BLOB NOT NULL, topic BLOB NOT NULL, status INTEGER NOT NULL CHECK(status IN (0,1)), failed INTEGER NOT NULL CHECK(failed IN (0,1)), created_ms INTEGER NOT NULL, closed_ms INTEGER NOT NULL, note_id INTEGER NOT NULL CHECK(note_id>=0), revision INTEGER NOT NULL CHECK(revision>=0), PRIMARY KEY(owner,id)) STRICT",
	"CREATE TABLE turns (owner INTEGER NOT NULL, thread BLOB NOT NULL, seq INTEGER NOT NULL CHECK(seq>=0), role INTEGER NOT NULL CHECK(role BETWEEN 0 AND 2), body BLOB NOT NULL CHECK(length(body)<=65536), cited BLOB NOT NULL, drone BLOB NOT NULL, PRIMARY KEY(owner,thread,seq)) STRICT",
	"CREATE TABLE archive_intents (owner INTEGER NOT NULL, thread BLOB NOT NULL, note_id INTEGER NOT NULL CHECK(note_id>0), dir_dev INTEGER NOT NULL, dir_ino INTEGER NOT NULL, digest BLOB NOT NULL CHECK(length(digest)=32), PRIMARY KEY(owner,thread)) STRICT",
	"CREATE TABLE promote_intents (owner INTEGER NOT NULL, thread BLOB NOT NULL, title BLOB NOT NULL, note_id INTEGER NOT NULL, dir_dev INTEGER NOT NULL, dir_ino INTEGER NOT NULL, parent INTEGER NOT NULL, board_version INTEGER NOT NULL, task_id INTEGER NOT NULL CHECK(task_id>0), PRIMARY KEY(owner,thread,title)) STRICT",
	"CREATE TABLE links (owner INTEGER NOT NULL, thread BLOB NOT NULL, title BLOB NOT NULL, note_id INTEGER NOT NULL, task_id INTEGER NOT NULL CHECK(task_id>0), handback_key BLOB NOT NULL UNIQUE, handback_text BLOB NOT NULL, handback_topic BLOB NOT NULL, PRIMARY KEY(owner,thread,title)) STRICT",
	"CREATE TABLE close_hooks (owner INTEGER NOT NULL, thread BLOB NOT NULL, note_id INTEGER NOT NULL, PRIMARY KEY(owner,thread)) STRICT",
	"CREATE TABLE requests (id BLOB NOT NULL, owner INTEGER NOT NULL, op INTEGER NOT NULL, input BLOB NOT NULL, state INTEGER NOT NULL CHECK(state IN (1,2,3)), thread BLOB NOT NULL, json BLOB NOT NULL, body BLOB NOT NULL, PRIMARY KEY(id)) STRICT",
}

Thread :: struct {
	topic:      string,
	status:     rs.Status,
	failed:     bool,
	pending:    bool, // an archive or promote intent is open
	created_ms: i64,
	closed_ms:  i64, // zero while open
	note_id:    u64, // zero until archived
	revision:   u64,
	last_seq:   i64, // -1 without turns
}

Turn :: struct {
	seq:   u64,
	role:  rs.Role,
	text:  string,
	cited: []string,
	drone: string,
}

// One consistent read of a thread and its ordered turns.
Snapshot :: struct {
	allocator: mem.Allocator,
	thread:    Thread,
	turns:     []Turn,
}

snapshot_release :: proc(s: ^Snapshot) {
	a := s.allocator
	turns_release(s.turns, a)
	delete(s.thread.topic, a)
	s^ = {}
}

// Also releases a partly filled list: an unset string or list is empty.
@(private)
turns_release :: proc(turns: []Turn, a: mem.Allocator) {
	for t in turns {
		delete(t.text, a)
		delete(t.drone, a)
		keys_release(t.cited, a)
	}
	delete(turns, a)
}

@(private)
keys_release :: proc(keys: []string, a: mem.Allocator) {
	for key in keys {delete(key, a)}
	delete(keys, a)
}

@(private)
owner_key :: proc(owner: u64) -> i64 {
	return i64(owner)
}

@(private)
ref_text :: proc(ref: ^rs.Thread_Ref) -> string {
	return string(ref.bytes[:])
}

@(private)
read_thread :: proc(c: ^Conn, owner: u64, ref: string, a: mem.Allocator) -> (t: Thread, err: Error) {
	look_up :: "SELECT topic,status,failed,created_ms,closed_ms,note_id,revision," +
		"(SELECT COALESCE(MAX(seq),-1) FROM turns WHERE turns.owner=?1 AND turns.thread=?2)," +
		"(SELECT count(*) FROM archive_intents i WHERE i.owner=?1 AND i.thread=?2)+(SELECT count(*) FROM promote_intents p WHERE p.owner=?1 AND p.thread=?2)" +
		" FROM threads WHERE owner=?1 AND id=?2"
	stmt := prepare(c.db, c.version == SCHEMA_VERSION ? look_up + THREAD_VISIBLE : look_up, owner_key(owner), ref) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return {}, .Not_Found}
	status := col_int(stmt, 1) or_return
	failed := col_int(stmt, 2) or_return
	t.created_ms = col_int(stmt, 3) or_return
	t.closed_ms = col_int(stmt, 4) or_return
	note := col_int(stmt, 5) or_return
	revision := col_int(stmt, 6) or_return
	t.last_seq = col_int(stmt, 7) or_return
	pending := col_int(stmt, 8) or_return
	if status < 0 || status > 1 || failed < 0 || failed > 1 || note < 0 || revision < 0 {return {}, .Corrupt}
	t.status = rs.Status(status)
	t.failed = failed == 1
	t.note_id = u64(note)
	t.revision = u64(revision)
	t.pending = pending != 0
	t.topic = col_text(stmt, 0, a) or_return
	if _, ok := rs.topic_normalize(t.topic); !ok {
		delete(t.topic, a)
		return {}, .Corrupt
	}
	return t, .None
}

@(private)
split_keys :: proc(joined: string, a: mem.Allocator) -> (out: []string, err: Error) {
	if len(joined) == 0 {return nil, .None}
	keys, aerr := make([]string, strings.count(joined, "\n") + 1, a)
	if aerr != nil {return nil, .Resource}
	published := false
	defer if !published {keys_release(keys, a)}
	rest := joined
	for i in 0 ..< len(keys) {
		end := strings.index_byte(rest, '\n')
		part := end < 0 ? rest : rest[:end]
		rest = end < 0 ? "" : rest[end + 1:]
		if _, _, ok := rs.doc_key_parse(part); !ok && !rs.run_key_valid(part) {return nil, .Corrupt}
		key, kerr := strings.clone(part, a)
		if kerr != nil {return nil, .Resource}
		keys[i] = key
	}
	published = true
	return keys, .None
}

// The list is made with the exact count, which the read transaction keeps, so
// releasing it returns the size that was allocated.
@(private)
read_turns :: proc(c: ^Conn, owner: u64, ref: string, a: mem.Allocator) -> (out: []Turn, err: Error) {
	count: i64
	{
		counting := prepare(c.db, "SELECT count(*) FROM turns WHERE owner=?1 AND thread=?2", owner_key(owner), ref) or_return
		defer finish(counting)
		found := step(counting) or_return
		if !found {return nil, .Corrupt}
		count = col_int(counting, 0) or_return
	}
	rows, aerr := make([]Turn, int(count), a)
	if aerr != nil {return nil, .Resource}
	published := false
	defer if !published {turns_release(rows, a)}
	stmt := prepare(c.db, "SELECT seq,role,body,cited,drone FROM turns WHERE owner=?1 AND thread=?2 ORDER BY seq", owner_key(owner), ref) or_return
	defer finish(stmt)
	at := 0
	for {
		found := step(stmt) or_return
		if !found {break}
		seq := col_int(stmt, 0) or_return
		role := col_int(stmt, 1) or_return
		if at >= len(rows) || seq != i64(at) || role < 0 || role > 2 {return nil, .Corrupt}
		turn := &rows[at]
		turn.seq, turn.role = u64(seq), rs.Role(role)
		turn.text = col_text(stmt, 2, a) or_return
		joined := col_text(stmt, 3, a) or_return
		cited, kerr := split_keys(joined, a)
		delete(joined, a)
		if kerr != .None {return nil, kerr}
		turn.cited = cited
		run_cited := false
		for key in cited {
			if rs.run_key_valid(key) {run_cited = true}
		}
		if run_cited && (len(cited) != 1 || turn.role != .Bot || c.version != SCHEMA_VERSION) {return nil, .Corrupt}
		if turn.role == .Bot && c.version == SCHEMA_VERSION {
			validate_run_citation(c, owner, ref, seq, cited, run_cited) or_return
		}
		turn.drone = col_text(stmt, 4, a) or_return
		if turn.role == .DroneRef {
			// Both columns hold the one drone ID.
			_, id_ok := rs.thread_ref_parse(turn.drone)
			if !id_ok || turn.text != turn.drone {return nil, .Corrupt}
		} else if len(turn.drone) != 0 {
			return nil, .Corrupt
		}
		at += 1
	}
	if at != len(rows) {return nil, .Corrupt}
	published = true
	return rows, .None
}

when ODIN_TEST {
	// Counts whole history reads of this thread. No product build has it.
	@(thread_local)
	full_loads: int
}

// Read one owned thread. A missing database or another owner is Not_Found.
load :: proc(root: string, owner: u64, ref: rs.Thread_Ref, allocator := context.allocator) -> (s: Snapshot, err: Error) {
	r := ref
	when ODIN_TEST {full_loads += 1}
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	s.allocator = allocator
	s.thread = read_thread(&c, owner, ref_text(&r), allocator) or_return
	turns, terr := read_turns(&c, owner, ref_text(&r), allocator)
	if terr != .None {
		delete(s.thread.topic, allocator)
		return {}, terr
	}
	s.turns = turns
	return s, .None
}

// ---- Receipts -------------------------------------------------------------

Operation :: enum u8 {
	Ask,
	Close,
	Promote,
	Cancel,
	Remove,
}

Receipt :: struct {
	status: rs.Receipt_Status,
	owner:  u64,
	op:     Operation,
	input:  string,
	thread: string,
	json:   string,
	body:   string,
}

receipt_release :: proc(r: ^Receipt, a := context.allocator) {
	delete(r.input, a)
	delete(r.thread, a)
	delete(r.json, a)
	delete(r.body, a)
	r^ = {}
}

// The fresh Pending request one command observes.
Request :: struct {
	id:    string,
	owner: u64,
	op:    Operation,
	input: string,
}

// The result a Done receipt carries.
Result :: struct {
	json: string,
	body: string,
}

request_begin :: proc(root: string, q: Request) -> Error {
	if q.op > .Promote {return .Invalid}
	c := open_conn(root, true, true) or_return
	defer close_conn(&c)
	insert_request(&c, q) or_return
	return commit(&c)
}

@(private)
insert_request :: proc(c: ^Conn, q: Request) -> Error {
	return exec(c.db, "INSERT INTO requests VALUES(?1,?2,?3,?4,1,?5,?5,?5)", q.id, owner_key(q.owner), i64(q.op), q.input, "")
}

// A failure receipt is not a domain effect.
request_fail :: proc(root: string, q: Request) -> Error {
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	if c.version == SCHEMA_VERSION && (attempt_id_exists(&c, q.id) or_return) {return .Conflict}
	settle(&c, "UPDATE requests SET state=3 WHERE id=?1 AND owner=?2 AND op=?3 AND input=?4 AND state=1 RETURNING 1",
		q.id, owner_key(q.owner), i64(q.op), q.input) or_return
	return commit(&c)
}

// A receipt is settled only by the request that made it: the same identity,
// owner, operation and exact input bytes, and only while it is Pending. Any
// other request is Conflict, and the transaction with its effects rolls back.
@(private)
settle :: proc(c: ^Conn, sql: cstring, args: ..Arg) -> Error {
	stmt := prepare(c.db, sql, ..args) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return .Conflict}
	_ = step(stmt) or_return
	return .None
}

@(private)
request_done :: proc(c: ^Conn, q: Request, thread: string, result: Result) -> Error {
	return settle(c, "UPDATE requests SET state=2,thread=?5,json=?6,body=?7 WHERE id=?1 AND owner=?2 AND op=?3 AND input=?4 AND state=1 RETURNING 1",
		q.id, owner_key(q.owner), i64(q.op), q.input, thread, result.json, result.body)
}

receipt :: proc(root: string, id: string, allocator := context.allocator) -> (r: Receipt, err: Error) {
	c, oerr := open_conn(root, false, false)
	if oerr == .Not_Found {return {}, .None}
	if oerr != .None {return {}, oerr}
	defer close_conn(&c)
	return read_receipt(&c, id, allocator)
}

@(private)
read_receipt :: proc(c: ^Conn, id: string, allocator: mem.Allocator) -> (r: Receipt, err: Error) {
	stmt := prepare(c.db, "SELECT owner,op,state,input,thread,json,body FROM requests WHERE id=?1", id) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return {}, .None}
	owner := col_int(stmt, 0) or_return
	op := col_int(stmt, 1) or_return
	state := col_int(stmt, 2) or_return
	if op < 0 || state < 1 || state > 3 {return {}, .Corrupt}
	if op > i64(Operation.Promote) {
		if c.version != SCHEMA_VERSION || op > i64(Operation.Remove) || state != i64(rs.Receipt_Status.Done) {return {}, .Corrupt}
		control_receipt_valid(c, id, owner, Operation(op)) or_return
	}
	// Built aside and published once: r is copied out before any defer runs.
	built := Receipt{owner = u64(owner), op = Operation(op), status = rs.Receipt_Status(state)}
	published := false
	defer if !published {receipt_release(&built, allocator)}
	built.input = col_text(stmt, 3, allocator) or_return
	built.thread = col_text(stmt, 4, allocator) or_return
	built.json = col_text(stmt, 5, allocator) or_return
	built.body = col_text(stmt, 6, allocator) or_return
	published = true
	return built, .None
}

// ---- Appends --------------------------------------------------------------

@(private)
insert_thread :: proc(c: ^Conn, owner: u64, ref, topic: string, now_ms: i64) -> Error {
	return exec(c.db, "INSERT INTO threads VALUES(?1,?2,?3,0,0,?4,0,0,0)", owner_key(owner), ref, topic, now_ms)
}

@(private)
insert_turn :: proc(c: ^Conn, owner: u64, ref: string, seq: i64, role: rs.Role, text, cited, drone: string) -> Error {
	return exec(c.db, "INSERT INTO turns VALUES(?1,?2,?3,?4,?5,?6,?7)", owner_key(owner), ref, seq, i64(role), text, cited, drone)
}

Ask_Commit :: struct {
	ref:      rs.Thread_Ref,
	topic:    string,
	create:   bool,
	revision: u64, // observed before the agent turn
	question: string, // redacted
	answer:   string, // redacted
	cited:    []string,
	drones:   []string, // drone IDs, oldest first, borrowed; at most rs.MAX_DRONES
	now_ms:   i64,
}

// Commit new metadata, the question, one DroneRef turn per drone, the answer
// and the Done receipt together. The same revision is compared again inside the
// write transaction, and the whole transcript is bounded there: Full refuses a
// batch whose single archive note would pass rs.TRANSCRIPT_MAX.
commit_ask :: proc(root: string, q: Request, a: Ask_Commit, result: Result) -> Error {
	return commit_ask_impl(root, q, a, result, false)
}

commit_tracked_ask :: proc(root: string, q: Request, a: Ask_Commit, result: Result) -> Error {
	return commit_ask_impl(root, q, a, result, true)
}

@(private)
commit_ask_impl :: proc(root: string, q: Request, a: Ask_Commit, result: Result, tracked: bool) -> Error {
	if q.op != .Ask {return .Conflict}
	ac := a
	ref := ref_text(&ac.ref)
	if len(a.question) > rs.MAX_TURN_BYTES || len(a.answer) > rs.MAX_TURN_BYTES {return .Invalid}
	if len(a.drones) > rs.MAX_DRONES {return .Invalid}
	for id in a.drones {
		if _, ok := rs.thread_ref_parse(id); !ok {return .Invalid}
	}
	cited, jerr := strings.join(a.cited, "\n", context.temp_allocator)
	if jerr != nil {return .Resource}
	added := rs.transcript_turn_bytes(.Bot, len(a.answer))
	added += u64(len(a.drones)) * rs.transcript_turn_bytes(.DroneRef, rs.REF_BYTES)
	question_bytes := rs.transcript_turn_bytes(.User, len(a.question))
	// An append sizes the stored turns in a read transaction, so the writer is
	// not held for that scan, and then takes the writer on the same connection.
	// Under a rollback journal the scan can still delay another writer's commit.
	c := open_conn(root, a.create, false) or_return
	defer close_conn(&c)
	turn_bytes: u64
	version: i64
	if !a.create {
		turn_bytes = stored_turn_bytes(&c, q.owner, ref) or_return
		version = scalar(c.db, "PRAGMA data_version") or_return
		take_writer(&c) or_return
		// Another connection committed between the two transactions: the format
		// checked at open and the sum may both be stale.
		current := scalar(c.db, "PRAGMA data_version") or_return
		if current != version || c.version == 1 {
			validate(&c, false) or_return
			turn_bytes = stored_turn_bytes(&c, q.owner, ref) or_return
		}
	}
	if tracked {
		now := attempt_now()
		live := require_live_attempt(&c, q, ref, a, now)
		if live == .Expired {
			attempt_expire(&c, q.owner, ref, now, q.id) or_return
			commit(&c) or_return
		}
		live or_return
	} else {
		// The legacy entry is only for receipts without an attempt.
		if c.version == SCHEMA_VERSION && (attempt_id_exists(&c, q.id) or_return) {return .Conflict}
		for key in a.cited {
			if _, _, ok := rs.doc_key_parse(key); !ok {return .Invalid}
		}
	}
	last := i64(-1)
	pending := false
	if a.create {
		if !rs.transcript_fits(rs.transcript_header_bytes(len(a.topic)), added + question_bytes) {return .Full}
		insert_thread(&c, q.owner, ref, a.topic, a.now_ms) or_return
	} else {
		t := read_thread(&c, q.owner, ref, context.temp_allocator) or_return
		topic, _ := rs.topic_normalize(a.topic)
		stored, _ := rs.topic_normalize(t.topic)
		last = t.last_seq
		// The last non drone turn is the same unanswered question.
		{
			stmt := prepare(c.db, "SELECT role,body FROM turns WHERE owner=?1 AND thread=?2 AND role<>2 ORDER BY seq DESC LIMIT 1", owner_key(q.owner), ref) or_return
			defer finish(stmt)
			found := step(stmt) or_return
			if found {
				role := col_int(stmt, 0) or_return
				body := col_text(stmt, 1, context.temp_allocator) or_return
				pending = role == i64(rs.Role.User) && body == a.question
			}
		}
		facts := rs.Thread_Facts{
			owner = q.owner, topic = stored, status = t.status, failed = t.failed,
			archived = t.note_id != 0, conflict = t.pending, revision = t.revision, last_seq = t.last_seq,
			bytes = rs.transcript_header_bytes(len(t.topic)) + turn_bytes,
		}
		// A reused question is already counted in the stored transcript.
		admission := rs.Admission{
			owner = q.owner, topic = topic, revision = a.revision, width = u64(2 + len(a.drones)),
			added = pending ? added : added + question_bytes,
		}
		#partial switch rs.admit_append(facts, admission) {
		case .Admitted:
		case .Overflow: return .Full
		case: return .Conflict
		}
	}
	if !pending {
		last += 1
		insert_turn(&c, q.owner, ref, last, .User, a.question, "", "") or_return
	}
	// The read side requires both columns of a DroneRef turn to be the drone ID.
	for id in a.drones {
		last += 1
		insert_turn(&c, q.owner, ref, last, .DroneRef, id, "", id) or_return
	}
	insert_turn(&c, q.owner, ref, last + 1, .Bot, a.answer, cited, "") or_return
	exec(c.db, "UPDATE threads SET revision=revision+1 WHERE owner=?1 AND id=?2", owner_key(q.owner), ref) or_return
	if tracked {publish_attempt(&c, q.id, last + 1) or_return}
	request_done(&c, q, ref, result) or_return
	return commit(&c)
}

when ODIN_TEST {
	// Turn rows the size aggregate visited, apart for a holder of the writer.
	// before_writer runs between the read and the write transaction of an append.
	// No product build has these.
	@(private, thread_local)
	summed_reading, summed_writing: i64
	@(private, thread_local)
	before_writer: proc()
}

// End the read transaction and take the writer.
@(private)
take_writer :: proc(c: ^Conn) -> Error {
	commit(c) or_return
	when ODIN_TEST {if before_writer != nil {before_writer()}}
	exec(c.db, "BEGIN IMMEDIATE") or_return
	c.in_txn, c.writing = true, true
	return .None
}

// The transcript size of the stored turns, without the header. length() of a
// blob reads no content, but every turn row is visited.
@(private)
stored_turn_bytes :: proc(c: ^Conn, owner: u64, ref: string) -> (bytes: u64, err: Error) {
	stmt := prepare(c.db, "SELECT COALESCE(SUM(length(body)+CASE role WHEN 0 THEN ?3 WHEN 1 THEN ?4 ELSE ?5+length(body) END),0),count(*) FROM turns WHERE owner=?1 AND thread=?2",
		owner_key(owner), ref, i64(rs.transcript_turn_bytes(.User, 0)), i64(rs.transcript_turn_bytes(.Bot, 0)),
		i64(rs.transcript_turn_bytes(.DroneRef, 0))) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return 0, .Corrupt}
	turns := col_int(stmt, 0) or_return
	if turns < 0 {return 0, .Corrupt}
	when ODIN_TEST {
		rows := col_int(stmt, 1) or_return
		if c.writing {summed_writing += rows} else {summed_reading += rows}
	}
	return u64(turns), .None
}

// A thread holding one unanswered question, for a host that hands a
// conversation over before any answer exists.
create_handoff :: proc(root: string, owner: u64, ref: rs.Thread_Ref, topic, question: string, now_ms: i64) -> Error {
	r := ref
	normalized, ok := rs.topic_normalize(topic)
	if !ok || len(question) > rs.MAX_TURN_BYTES {return .Invalid}
	c := open_conn(root, true, true) or_return
	defer close_conn(&c)
	n := normalized
	insert_thread(&c, owner, ref_text(&r), string(n.bytes[:n.n]), now_ms) or_return
	insert_turn(&c, owner, ref_text(&r), 0, .User, question, "", "") or_return
	return commit(&c)
}

// The Failed overlay. It preserves history and refuses new turns.
mark_failed :: proc(root: string, owner: u64, ref: rs.Thread_Ref) -> Error {
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	_ = read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
	exec(c.db, "UPDATE threads SET failed=1,revision=revision+1 WHERE owner=?1 AND id=?2", owner_key(owner), ref_text(&r)) or_return
	return commit(&c)
}

// ---- Archive and close ----------------------------------------------------

Archive_Intent :: struct {
	note_id:          u64,
	dir_dev, dir_ino: u64,
	digest:           [32]u8,
}

archive_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref) -> (i: Archive_Intent, found: bool, err: Error) {
	r := ref
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	return read_archive_intent(&c, owner, ref_text(&r))
}

@(private)
read_archive_intent :: proc(c: ^Conn, owner: u64, ref: string) -> (i: Archive_Intent, found: bool, err: Error) {
	stmt := prepare(c.db, "SELECT note_id,dir_dev,dir_ino,digest FROM archive_intents WHERE owner=?1 AND thread=?2", owner_key(owner), ref) or_return
	defer finish(stmt)
	found = step(stmt) or_return
	if !found {return {}, false, .None}
	note := col_int(stmt, 0) or_return
	dev := col_int(stmt, 1) or_return
	ino := col_int(stmt, 2) or_return
	digest := col_text(stmt, 3, context.temp_allocator) or_return
	if note <= 0 || len(digest) != 32 {return {}, false, .Corrupt}
	i = {note_id = u64(note), dir_dev = u64(dev), dir_ino = u64(ino)}
	copy(i.digest[:], digest)
	return i, true, .None
}

// Record the intent before any publication, or replace exactly the prior one the
// caller read (nil: it read none). Conflict: the thread or the intent moved, or
// the note is already recorded; read again.
put_archive_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref, revision: u64, prior: Maybe(Archive_Intent), i: Archive_Intent) -> Error {
	r := ref
	intent := i
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, owner, ref_text(&r)) or_return
	t := read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
	if t.revision != revision {return .Conflict}
	current, found := read_archive_intent(&c, owner, ref_text(&r)) or_return
	read, had := prior.?
	if rs.claim_intent(t.note_id != 0, found == had && (!found || current == read)) != .Write {return .Conflict}
	exec(c.db, "INSERT OR REPLACE INTO archive_intents VALUES(?1,?2,?3,?4,?5,?6)", owner_key(owner), ref_text(&r),
		i64(i.note_id), i64(i.dir_dev), i64(i.dir_ino), string(intent.digest[:])) or_return
	return commit(&c)
}

// Record the note published under the intent the caller read or claimed. The
// first recording needs exactly that intent still open. A repeat for the
// recorded note succeeds without a write; anything else is Conflict and changes
// nothing.
record_archive :: proc(root: string, owner: u64, ref: rs.Thread_Ref, intent: Archive_Intent) -> Error {
	r := ref
	expected := intent
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, owner, ref_text(&r)) or_return
	t := read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
	current, found := read_archive_intent(&c, owner, ref_text(&r)) or_return
	switch rs.complete_intent(t.note_id, current.note_id, expected.note_id, found && current == expected) {
	case .Finished: return .None
	case .Stale: return .Conflict
	case .Write:
	}
	exec(c.db, "UPDATE threads SET note_id=?3,revision=revision+1 WHERE owner=?1 AND id=?2 AND note_id=0", owner_key(owner), ref_text(&r), i64(expected.note_id)) or_return
	exec(c.db, "DELETE FROM archive_intents WHERE owner=?1 AND thread=?2", owner_key(owner), ref_text(&r)) or_return
	return commit(&c)
}

// Status, first close time, one durable hook intent and the Done receipt. A
// repeat changes neither the time nor the hook.
commit_close :: proc(root: string, q: Request, ref: rs.Thread_Ref, note_id: u64, now_ms: i64, result: Result) -> Error {
	if q.op != .Close {return .Conflict}
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, q.owner, ref_text(&r)) or_return
	t := read_thread(&c, q.owner, ref_text(&r), context.temp_allocator) or_return
	// The result names this note, so it must be the recorded one.
	if note_id == 0 || t.note_id != note_id {return .Conflict}
	if t.status == .Open {
		exec(c.db, "UPDATE threads SET status=1,closed_ms=?3,revision=revision+1 WHERE owner=?1 AND id=?2", owner_key(q.owner), ref_text(&r), now_ms) or_return
		exec(c.db, "INSERT OR IGNORE INTO close_hooks VALUES(?1,?2,?3)", owner_key(q.owner), ref_text(&r), i64(t.note_id)) or_return
	}
	request_done(&c, q, ref_text(&r), result) or_return
	return commit(&c)
}

// The note of a thread's one durable close hook, readable for independent
// verification.
close_hook :: proc(root: string, owner: u64, ref: rs.Thread_Ref) -> (note_id: u64, found: bool, err: Error) {
	r := ref
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	stmt := prepare(c.db, "SELECT note_id FROM close_hooks WHERE owner=?1 AND thread=?2", owner_key(owner), ref_text(&r)) or_return
	defer finish(stmt)
	has_row := step(stmt) or_return
	if !has_row {return 0, false, .None}
	v := col_int(stmt, 0) or_return
	if v <= 0 {return 0, false, .Corrupt}
	return u64(v), true, .None
}

// ---- Promotion ------------------------------------------------------------

Promote_Intent :: struct {
	note_id:          u64,
	dir_dev, dir_ino: u64,
	parent:           u64,
	board_version:    u64,
	task_id:          u64,
}

promote_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref, title: string) -> (i: Promote_Intent, found: bool, err: Error) {
	r := ref
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	return read_promote_intent(&c, owner, ref_text(&r), title)
}

@(private)
read_promote_intent :: proc(c: ^Conn, owner: u64, ref, title: string) -> (i: Promote_Intent, found: bool, err: Error) {
	stmt := prepare(c.db, "SELECT note_id,dir_dev,dir_ino,parent,board_version,task_id FROM promote_intents WHERE owner=?1 AND thread=?2 AND title=?3",
		owner_key(owner), ref, title) or_return
	defer finish(stmt)
	found = step(stmt) or_return
	if !found {return {}, false, .None}
	v: [6]i64
	for col in 0 ..< 6 {v[col] = col_int(stmt, i32(col)) or_return}
	i = {
		note_id = u64(v[0]), dir_dev = u64(v[1]), dir_ino = u64(v[2]),
		parent = u64(v[3]), board_version = u64(v[4]), task_id = u64(v[5]),
	}
	return i, true, .None
}

// The task of the recorded link of exactly this owner, thread and title, or zero.
@(private)
linked_task :: proc(c: ^Conn, owner: u64, ref, title: string) -> (task: u64, err: Error) {
	stmt := prepare(c.db, "SELECT task_id FROM links WHERE owner=?1 AND thread=?2 AND title=?3", owner_key(owner), ref, title) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return 0, .None}
	v := col_int(stmt, 0) or_return
	if v <= 0 {return 0, .Corrupt}
	return u64(v), .None
}

// Record the intent for a card, or replace exactly the prior one the caller read
// (nil: it read none). Conflict: the title is already linked, the intent moved or
// the note is not the thread's recorded one; read again.
put_promote_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref, title: string, prior: Maybe(Promote_Intent), i: Promote_Intent) -> Error {
	r := ref
	if i.board_version > u64(max(i64)) || i.task_id > u64(max(i64)) {return .Invalid}
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, owner, ref_text(&r)) or_return
	t := read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
	if t.note_id == 0 || t.note_id != i.note_id {return .Conflict}
	linked := linked_task(&c, owner, ref_text(&r), title) or_return
	current, found := read_promote_intent(&c, owner, ref_text(&r), title) or_return
	read, had := prior.?
	if rs.claim_intent(linked != 0, found == had && (!found || current == read)) != .Write {return .Conflict}
	exec(c.db, "INSERT OR REPLACE INTO promote_intents VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)", owner_key(owner), ref_text(&r), title,
		i64(i.note_id), i64(i.dir_dev), i64(i.dir_ino), i64(i.parent), i64(i.board_version), i64(i.task_id)) or_return
	return commit(&c)
}

// The recorded publication, readable for independent verification.
Link :: struct {
	owner:          u64,
	thread:         rs.Thread_Ref,
	title:          string,
	note_id:        u64,
	task_id:        u64,
	handback_key:   string,
	handback_text:  string,
	handback_topic: string,
}

link_release :: proc(l: ^Link, a := context.allocator) {
	delete(l.title, a)
	delete(l.handback_key, a)
	delete(l.handback_text, a)
	delete(l.handback_topic, a)
	l^ = {}
}

link_get :: proc(root: string, owner: u64, ref: rs.Thread_Ref, title: string, allocator := context.allocator) -> (l: Link, found: bool, err: Error) {
	r := ref
	c := open_conn(root, false, false) or_return
	defer close_conn(&c)
	stmt := prepare(c.db, "SELECT note_id,task_id,handback_key,handback_text,handback_topic FROM links WHERE owner=?1 AND thread=?2 AND title=?3",
		owner_key(owner), ref_text(&r), title) or_return
	defer finish(stmt)
	// found stays false until every copy succeeded.
	has_row := step(stmt) or_return
	if !has_row {return {}, false, .None}
	note := col_int(stmt, 0) or_return
	task := col_int(stmt, 1) or_return
	// Built aside and published once: l is copied out before any defer runs.
	built := Link{owner = owner, thread = ref, note_id = u64(note), task_id = u64(task)}
	published := false
	defer if !published {link_release(&built, allocator)}
	name, nerr := strings.clone(title, allocator)
	if nerr != nil {return {}, false, .Resource}
	built.title = name
	built.handback_key = col_text(stmt, 2, allocator) or_return
	built.handback_text = col_text(stmt, 3, allocator) or_return
	built.handback_topic = col_text(stmt, 4, allocator) or_return
	published = true
	return built, true, .None
}

// Link, hand-back, intent removal and Done receipt in one transaction. intent is
// the one the caller published the card under, nil when it read the recorded link.
commit_promotion :: proc(root: string, q: Request, l: Link, intent: Maybe(Promote_Intent), result: Result) -> Error {
	if q.op != .Promote {return .Conflict}
	lc := l
	ref := ref_text(&lc.thread)
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, q.owner, ref) or_return
	// Only the unchanged open intent, or a repeat of the recorded task, completes.
	t := read_thread(&c, q.owner, ref, context.temp_allocator) or_return
	if l.note_id == 0 || t.note_id != l.note_id {return .Conflict}
	recorded := linked_task(&c, q.owner, ref, l.title) or_return
	current, found := read_promote_intent(&c, q.owner, ref, l.title) or_return
	expected, has := intent.?
	same := has && found && current == expected && current.note_id == l.note_id && current.task_id == l.task_id
	if rs.complete_intent(recorded, current.task_id, l.task_id, same) == .Stale {return .Conflict}
	exec(c.db, "INSERT OR IGNORE INTO links VALUES(?1,?2,?3,?4,?5,?6,?7,?8)", owner_key(q.owner), ref, l.title,
		i64(l.note_id), i64(l.task_id), l.handback_key, l.handback_text, l.handback_topic) or_return
	// The insert is a no-op when this promotion is already recorded. It is also one
	// when another board handed out the same task number, whose hand-back owns the key.
	{
		stmt := prepare(c.db, "SELECT 1 FROM links WHERE owner=?1 AND thread=?2 AND title=?3 AND task_id=?4 AND handback_key=?5",
			owner_key(q.owner), ref, l.title, i64(l.task_id), l.handback_key) or_return
		defer finish(stmt)
		if !(step(stmt) or_return) {return .Conflict}
	}
	exec(c.db, "DELETE FROM promote_intents WHERE owner=?1 AND thread=?2 AND title=?3", owner_key(q.owner), ref, l.title) or_return
	request_done(&c, q, ref, result) or_return
	return commit(&c)
}

// Complete a repeat of an already recorded promotion.
commit_repeat :: proc(root: string, q: Request, ref: rs.Thread_Ref, result: Result) -> Error {
	if q.op != .Promote {return .Conflict}
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	ordinary_handover_guard(&c, q.owner, ref_text(&r)) or_return
	_ = read_thread(&c, q.owner, ref_text(&r), context.temp_allocator) or_return
	request_done(&c, q, ref_text(&r), result) or_return
	return commit(&c)
}
