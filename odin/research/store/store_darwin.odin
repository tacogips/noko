#+build darwin
// Owner scoped persistence of research threads, intents, links, hand-backs and
// receipts in one private database. Every call opens, uses one transaction and
// closes. No database handle leaves this package. Inputs are borrowed through
// return. Returned values are owned by the caller's allocator.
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
	for t in s.turns {
		delete(t.text, a)
		delete(t.drone, a)
		for key in t.cited {delete(key, a)}
		delete(t.cited, a)
	}
	delete(s.turns, a)
	delete(s.thread.topic, a)
	s^ = {}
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
	stmt := prepare(c.db, "SELECT topic,status,failed,created_ms,closed_ms,note_id,revision," +
		"(SELECT COALESCE(MAX(seq),-1) FROM turns WHERE turns.owner=?1 AND turns.thread=?2)," +
		"(SELECT count(*) FROM archive_intents i WHERE i.owner=?1 AND i.thread=?2)+(SELECT count(*) FROM promote_intents p WHERE p.owner=?1 AND p.thread=?2)" +
		" FROM threads WHERE owner=?1 AND id=?2", owner_key(owner), ref) or_return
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
	keys := make([]string, strings.count(joined, "\n") + 1, a)
	rest := joined
	for i in 0 ..< len(keys) {
		end := strings.index_byte(rest, '\n')
		part := end < 0 ? rest : rest[:end]
		rest = end < 0 ? "" : rest[end + 1:]
		if _, _, ok := rs.doc_key_parse(part); !ok {
			for k in keys[:i] {delete(k, a)}
			delete(keys, a)
			return nil, .Corrupt
		}
		keys[i] = strings.clone(part, a)
	}
	return keys, .None
}

@(private)
read_turns :: proc(c: ^Conn, owner: u64, ref: string, a: mem.Allocator) -> (out: []Turn, err: Error) {
	rows := make([dynamic]Turn, a)
	defer if err != .None {
		s := Snapshot{allocator = a, turns = rows[:]}
		snapshot_release(&s)
	}
	stmt := prepare(c.db, "SELECT seq,role,body,cited,drone FROM turns WHERE owner=?1 AND thread=?2 ORDER BY seq", owner_key(owner), ref) or_return
	defer finish(stmt)
	for {
		found := step(stmt) or_return
		if !found {break}
		seq := col_int(stmt, 0) or_return
		role := col_int(stmt, 1) or_return
		if seq != i64(len(rows)) || role < 0 || role > 2 {return nil, .Corrupt}
		turn := Turn{seq = u64(seq), role = rs.Role(role)}
		turn.text = col_text(stmt, 2, a) or_return
		append(&rows, turn)
		at := len(rows) - 1
		joined := col_text(stmt, 3, a) or_return
		cited, kerr := split_keys(joined, a)
		delete(joined, a)
		if kerr != .None {return nil, kerr}
		rows[at].cited = cited
		rows[at].drone = col_text(stmt, 4, a) or_return
		if rows[at].role == .DroneRef {
			_, id_ok := rs.thread_ref_parse(rows[at].drone)
			_, out_ok := rs.thread_ref_parse(rows[at].text)
			if !id_ok || !out_ok {return nil, .Corrupt}
		} else if len(rows[at].drone) != 0 {
			return nil, .Corrupt
		}
	}
	return rows[:], .None
}

// Read one owned thread. A missing database or another owner is Not_Found.
load :: proc(root: string, owner: u64, ref: rs.Thread_Ref, allocator := context.allocator) -> (s: Snapshot, err: Error) {
	r := ref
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
	c := open_conn(root, true, true) or_return
	defer close_conn(&c)
	exec(c.db, "INSERT INTO requests VALUES(?1,?2,?3,?4,1,?5,?5,?5)", q.id, owner_key(q.owner), i64(q.op), q.input, "") or_return
	return commit(&c)
}

// A failure receipt is not a domain effect.
request_fail :: proc(root: string, q: Request) -> Error {
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	exec(c.db, "UPDATE requests SET state=3 WHERE id=?1 AND owner=?2 AND state=1", q.id, owner_key(q.owner)) or_return
	return commit(&c)
}

@(private)
request_done :: proc(c: ^Conn, q: Request, thread: string, result: Result) -> Error {
	stmt := prepare(c.db, "UPDATE requests SET state=2,thread=?3,json=?4,body=?5 WHERE id=?1 AND owner=?2 AND state=1 RETURNING 1",
		q.id, owner_key(q.owner), thread, result.json, result.body) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return .Conflict}
	_ = step(stmt) or_return
	return .None
}

receipt :: proc(root: string, id: string, allocator := context.allocator) -> (r: Receipt, err: Error) {
	c, oerr := open_conn(root, false, false)
	if oerr == .Not_Found {return {}, .None}
	if oerr != .None {return {}, oerr}
	defer close_conn(&c)
	stmt := prepare(c.db, "SELECT owner,op,state,input,thread,json,body FROM requests WHERE id=?1", id) or_return
	defer finish(stmt)
	found := step(stmt) or_return
	if !found {return {}, .None}
	owner := col_int(stmt, 0) or_return
	op := col_int(stmt, 1) or_return
	state := col_int(stmt, 2) or_return
	if op < 0 || op > 2 || state < 1 || state > 3 {return {}, .Corrupt}
	r.owner = u64(owner)
	r.op = Operation(op)
	r.status = rs.Receipt_Status(state)
	defer if err != .None {receipt_release(&r, allocator)}
	r.input = col_text(stmt, 3, allocator) or_return
	r.thread = col_text(stmt, 4, allocator) or_return
	r.json = col_text(stmt, 5, allocator) or_return
	r.body = col_text(stmt, 6, allocator) or_return
	return r, .None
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
// write transaction.
commit_ask :: proc(root: string, q: Request, a: Ask_Commit, result: Result) -> Error {
	ac := a
	ref := ref_text(&ac.ref)
	if len(a.question) > rs.MAX_TURN_BYTES || len(a.answer) > rs.MAX_TURN_BYTES {return .Invalid}
	if len(a.drones) > rs.MAX_DRONES {return .Invalid}
	for id in a.drones {
		if _, ok := rs.thread_ref_parse(id); !ok {return .Invalid}
	}
	cited := strings.join(a.cited, "\n", context.temp_allocator)
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	last := i64(-1)
	pending := false
	if a.create {
		insert_thread(&c, q.owner, ref, a.topic, a.now_ms) or_return
	} else {
		t := read_thread(&c, q.owner, ref, context.temp_allocator) or_return
		topic, _ := rs.topic_normalize(a.topic)
		stored, _ := rs.topic_normalize(t.topic)
		facts := rs.Thread_Facts{
			owner = q.owner, topic = stored, status = t.status, failed = t.failed,
			archived = t.note_id != 0, conflict = t.pending, revision = t.revision, last_seq = t.last_seq,
		}
		if rs.admit_append(facts, {owner = q.owner, topic = topic, revision = a.revision, width = u64(2 + len(a.drones))}) != .Admitted {
			return .Conflict
		}
		last = t.last_seq
		// The last non drone turn is the same unanswered question.
		stmt := prepare(c.db, "SELECT role,body FROM turns WHERE owner=?1 AND thread=?2 AND role<>2 ORDER BY seq DESC LIMIT 1", owner_key(q.owner), ref) or_return
		defer finish(stmt)
		found := step(stmt) or_return
		if found {
			role := col_int(stmt, 0) or_return
			body := col_text(stmt, 1, context.temp_allocator) or_return
			pending = role == i64(rs.Role.User) && body == a.question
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
	request_done(&c, q, ref, result) or_return
	return commit(&c)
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
	stmt := prepare(c.db, "SELECT note_id,dir_dev,dir_ino,digest FROM archive_intents WHERE owner=?1 AND thread=?2", owner_key(owner), ref_text(&r)) or_return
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

// Record or replace the intent before any publication.
put_archive_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref, revision: u64, i: Archive_Intent) -> Error {
	r := ref
	intent := i
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	t := read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
	if t.revision != revision || t.note_id != 0 {return .Conflict}
	exec(c.db, "INSERT OR REPLACE INTO archive_intents VALUES(?1,?2,?3,?4,?5,?6)", owner_key(owner), ref_text(&r),
		i64(i.note_id), i64(i.dir_dev), i64(i.dir_ino), string(intent.digest[:])) or_return
	return commit(&c)
}

@(private)
apply_archive :: proc(c: ^Conn, owner: u64, ref: string, note_id: u64) -> Error {
	exec(c.db, "UPDATE threads SET note_id=?3,revision=revision+1 WHERE owner=?1 AND id=?2 AND note_id=0", owner_key(owner), ref, i64(note_id)) or_return
	return exec(c.db, "DELETE FROM archive_intents WHERE owner=?1 AND thread=?2", owner_key(owner), ref)
}

record_archive :: proc(root: string, owner: u64, ref: rs.Thread_Ref, note_id: u64) -> Error {
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	apply_archive(&c, owner, ref_text(&r), note_id) or_return
	return commit(&c)
}

// Status, first close time, one durable hook intent and the Done receipt. A
// repeat changes neither the time nor the hook.
commit_close :: proc(root: string, q: Request, ref: rs.Thread_Ref, now_ms: i64, result: Result) -> Error {
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	t := read_thread(&c, q.owner, ref_text(&r), context.temp_allocator) or_return
	if t.note_id == 0 {return .Conflict}
	if t.status == .Open {
		exec(c.db, "UPDATE threads SET status=1,closed_ms=?3,revision=revision+1 WHERE owner=?1 AND id=?2", owner_key(q.owner), ref_text(&r), now_ms) or_return
		exec(c.db, "INSERT OR IGNORE INTO close_hooks VALUES(?1,?2,?3)", owner_key(q.owner), ref_text(&r), i64(t.note_id)) or_return
	}
	request_done(&c, q, ref_text(&r), result) or_return
	return commit(&c)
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
	stmt := prepare(c.db, "SELECT note_id,dir_dev,dir_ino,parent,board_version,task_id FROM promote_intents WHERE owner=?1 AND thread=?2 AND title=?3",
		owner_key(owner), ref_text(&r), title) or_return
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

put_promote_intent :: proc(root: string, owner: u64, ref: rs.Thread_Ref, title: string, i: Promote_Intent) -> Error {
	r := ref
	if i.board_version > u64(max(i64)) || i.task_id > u64(max(i64)) {return .Invalid}
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	_ = read_thread(&c, owner, ref_text(&r), context.temp_allocator) or_return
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
	found = step(stmt) or_return
	if !found {return {}, false, .None}
	note := col_int(stmt, 0) or_return
	task := col_int(stmt, 1) or_return
	l = {owner = owner, thread = ref, note_id = u64(note), task_id = u64(task), title = strings.clone(title, allocator)}
	defer if err != .None {link_release(&l, allocator)}
	l.handback_key = col_text(stmt, 2, allocator) or_return
	l.handback_text = col_text(stmt, 3, allocator) or_return
	l.handback_topic = col_text(stmt, 4, allocator) or_return
	return l, true, .None
}

// Link, hand-back, intent removal and Done receipt in one transaction.
commit_promotion :: proc(root: string, q: Request, l: Link, result: Result) -> Error {
	lc := l
	ref := ref_text(&lc.thread)
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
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
	r := ref
	c := open_conn(root, true, false) or_return
	defer close_conn(&c)
	request_done(&c, q, ref_text(&r), result) or_return
	return commit(&c)
}
