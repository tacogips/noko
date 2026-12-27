package placementstore

import "core:crypto"
import placement "../placement"

LEASE_SCHEMA_VERSION :: 1

Lease_Identity :: struct {
	fingerprint: placement.Digest,
	device, inode: i64,
}

Lease_Authority :: struct {
	read_verifier, operate_verifier: placement.Digest,
	read_scope, operate_scope: u8,
}

Lease_Work :: struct {
	id: placement.Lease_Id,
	origin_peer: placement.Lease_Peer_Id,
	name: [MAX_NAME]u8,
	head: [MAX_HEAD]u8,
	name_len, head_len: u16,
}

Lease_Request :: struct {
	peer: placement.Lease_Peer_Id,
	epoch, generation: u32,
	retry: bool,
}

Lease_Request_State :: enum u8 {None, Pending, Admitted, Fenced, Unavailable, Budget, Capacity}

Lease_Attempt :: struct {
	tuple: placement.Lease_Tuple,
	charge, released: bool,
	assign, go, stop, ack: bool,
}

Lease_Receipt :: struct {
	length: u16,
	bytes: [MAX_RESULT]u8,
}

Lease_Control :: struct {
	state: placement.Lease_State,
	identity: Lease_Identity,
	authority: Lease_Authority,
	work: Lease_Work,
	request: Lease_Request,
	request_state: Lease_Request_State,
	history: [placement.MAX_ATTEMPTS]Lease_Attempt,
	receipt: Lease_Receipt,
	heartbeat: u64,
	revision: i64,
}

Lease_Store :: struct {
	handle: Store,
	write: bool,
	transaction: bool,
}

// Both stores use existing SQLite open modes, but have independent schemas.
// The host has already pinned the private root and validated the file/sidecar.
lease_open :: proc(path: string, mode: Mode) -> (Lease_Store, Error) {
	if len(path) < 1 || len(path) > 900 {return {}, .Invalid}
	encoded: [901]u8
	for byte, index in transmute([]u8)path {
		if byte == 0 {return {}, .Invalid}
		encoded[index] = byte
	}
	SQLITE_OPEN_NOFOLLOW :: 0x01000000
	flags := i32(SQLITE_OPEN_NOFOLLOW)
	switch mode {
	case .Read: flags |= SQLITE_OPEN_READONLY
	case .Write: flags |= SQLITE_OPEN_READWRITE
	case .Create: flags |= SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
	}
	db: rawptr
	rc := sqlite3_open_v2(cstring(raw_data(encoded[:])), &db, flags, nil)
	if rc != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		return {}, sql_error(rc)
	}
	err := sql_error(sqlite3_busy_timeout(db, 100 if mode != .Read else 0))
	_ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 16384)
	if err == .None {err = lease_run(db, "PRAGMA trusted_schema=OFF")}
	if err == .None {err = lease_run(db, "PRAGMA foreign_keys=ON")}
	if err == .None && mode != .Read {
		err = run(db, "PRAGMA journal_mode=DELETE")
		if err == .None {err = lease_run(db, "PRAGMA synchronous=FULL")}
	}
	if err != .None {
		_ = sqlite3_close(db)
		return {}, err
	}
	return {handle = {db = db, mode = mode}, write = mode != .Read}, .None
}

lease_close :: proc(s: ^Lease_Store) -> Error {
	if s.handle.db == nil {return .Invalid}
	if s.transaction {
		if e := lease_end(s, false); e != .None {
			_ = sqlite3_close(s.handle.db)
			s^ = {}
			return e
		}
	}
	err := sql_error(sqlite3_close(s.handle.db))
	if err == .None {s^ = {}}
	return err
}

lease_begin :: proc(s: ^Lease_Store, write: bool) -> Error {
	if s.handle.db == nil || s.transaction || (write && !s.write) {return .Invalid}
	sql: cstring = "BEGIN"
	if write {sql = "BEGIN IMMEDIATE"}
	err := lease_run(s.handle.db, sql)
	s.transaction = err == .None
	return err
}

lease_end :: proc(s: ^Lease_Store, commit: bool) -> Error {
	if !s.transaction {return .Invalid}
	sql: cstring = "ROLLBACK"
	if commit {sql = "COMMIT"}
	err := lease_run(s.handle.db, sql)
	if err == .None {
		s.transaction = false
	} else if commit {
		rollback := lease_run(s.handle.db, "ROLLBACK")
		if rollback == .None {
			s.transaction = false
			// SQLITE_BUSY on COMMIT leaves the transaction open. An explicit
			// successful rollback makes a client retry safe.
			if err == .Busy {return .Busy}
		}
		// An ambiguous commit is resolved by closing and reopening the store.
		return .Write_Failed
	}
	return err
}

@(private)
lease_run :: proc(db: rawptr, sql: cstring) -> Error {
	st, err := prep(db, sql)
	if err != .None {return err}
	rc := sqlite3_step(st)
	final := sqlite3_finalize(st)
	if rc != SQLITE_DONE {
		err = sql_error(rc)
		return .Corrupt if err == .None else err
	}
	return sql_error(final)
}

@(private)
Lease_SQL_Value :: union {i64, []u8}

@(private)
lease_write :: proc(db: rawptr, sql: cstring, values: ..Lease_SQL_Value) -> Error {
	st, err := prep(db, sql)
	if err != .None {return err}
	for value, index in values {
		bind_index := i32(index + 1)
		switch v in value {
		case i64: err = bind_i64(st, bind_index, v)
		case []u8: err = bind_blob(st, bind_index, v)
		case: err = .Invalid
		}
		if err != .None {break}
	}
	if err == .None {
		rc := sqlite3_step(st)
		if rc != SQLITE_DONE {
			err = sql_error(rc)
			if err == .None {err = .Corrupt}
		}
	}
	final := sql_error(sqlite3_finalize(st))
	return final if err == .None else err
}

@(private)
Lease_Row :: struct {
	stmt: rawptr,
	col: i32,
	valid: bool,
}

@(private)
lease_integer :: proc(r: ^Lease_Row, upper: i64) -> i64 {
	value, ok := col_i64(r.stmt, r.col)
	r.col += 1
	if !ok || value < 0 || value > upper {
		r.valid = false
		return 0
	}
	return value
}

@(private)
lease_bytes :: proc(r: ^Lease_Row, out: []u8, exact: bool = true) -> int {
	count, ok := col_blob(r.stmt, r.col, out)
	r.col += 1
	if !ok || (exact && count != len(out)) {r.valid = false}
	return count
}

@(private)
lease_row :: proc(db: rawptr, sql: cstring) -> (Lease_Row, Error) {
	stmt, err := prep(db, sql)
	if err != .None {return {}, err}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		_ = sqlite3_finalize(stmt)
		err = sql_error(rc)
		return {}, .Corrupt if err == .None else err
	}
	return {stmt = stmt, valid = true}, .None
}

@(private)
lease_row_end :: proc(r: ^Lease_Row) -> Error {
	rc := sqlite3_step(r.stmt)
	final := sql_error(sqlite3_finalize(r.stmt))
	if !r.valid || rc == SQLITE_ROW {return .Corrupt}
	if rc != SQLITE_DONE {return sql_error(rc)}
	return final
}

@(private)
lease_version :: proc(db: rawptr, peer: bool) -> Error {
	sql: cstring = "SELECT version FROM control WHERE id=1"
	if peer {sql = "SELECT version FROM peer WHERE id=1"}
	row, err := lease_row(db, sql)
	if err == .Write_Failed || err == .Missing {return .Corrupt}
	if err != .None {return err}
	version := lease_integer(&row, max(i64))
	if e := lease_row_end(&row); e != .None {return e}
	return .None if version == LEASE_SCHEMA_VERSION else .Version
}

// Only version, identity, verifiers and the two-bit scopes are read here.
// A caller compares its credential before loading enrollment or a job.
lease_authority :: proc(s: ^Lease_Store) -> (Lease_Authority, placement.Lease_Id, Error) {
	if !s.transaction {return {}, {}, .Invalid}
	db := s.handle.db
	if err := lease_version(db, false); err != .None {return {}, {}, err}
	row, err := lease_row(db, "SELECT realm,read_verifier,operate_verifier,read_scope,operate_scope FROM control WHERE id=1")
	if err != .None {return {}, {}, err}
	out: Lease_Authority
	realm: placement.Lease_Id
	_ = lease_bytes(&row, realm[:])
	_ = lease_bytes(&row, out.read_verifier[:])
	_ = lease_bytes(&row, out.operate_verifier[:])
	out.read_scope = u8(lease_integer(&row, 3))
	out.operate_scope = u8(lease_integer(&row, 3))
	if e := lease_row_end(&row); e != .None {return {}, {}, e}
	if realm == {} || out.read_scope == 0 || out.operate_scope == 0 ||
	   crypto.is_zero_constant_time(out.read_verifier[:]) == 1 || crypto.is_zero_constant_time(out.operate_verifier[:]) == 1 ||
	   crypto.compare_constant_time(out.read_verifier[:], out.operate_verifier[:]) == 1 {return {}, {}, .Corrupt}
	return out, realm, .None
}

lease_work_input :: proc(work: ^Lease_Work) -> (placement.Lease_Input, bool) {
	if work.id == {} || work.name_len == 0 || work.name_len > MAX_NAME || work.head_len > MAX_HEAD {return {}, false}
	name := work.name[:work.name_len]
	head := work.head[:work.head_len]
	if string(name) == "." || string(name) == ".." {return {}, false}
	for byte in name {
		if !((byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') ||
		     (byte >= '0' && byte <= '9') || byte == '.' || byte == '_' || byte == '-') {return {}, false}
	}
	canonical: [MAX_NAME + MAX_HEAD + 4]u8
	canonical[0], canonical[1] = u8(work.name_len >> 8), u8(work.name_len)
	at := 2 + copy(canonical[2:], name)
	canonical[at], canonical[at + 1] = u8(work.head_len >> 8), u8(work.head_len)
	at += 2 + copy(canonical[at + 2:], head)
	return {work.id, work.name_len, work.head_len, sha256(canonical[:at]), sha256(head)}, true
}

@(private)
LEASE_CONTROL_SCHEMA := [?]cstring{
	"CREATE TABLE control(id INTEGER PRIMARY KEY CHECK(id=1),version INTEGER NOT NULL,fingerprint BLOB NOT NULL CHECK(length(fingerprint)=32),device INTEGER NOT NULL,inode INTEGER NOT NULL,realm BLOB NOT NULL CHECK(length(realm)=16),boot BLOB NOT NULL CHECK(length(boot)=16),read_verifier BLOB NOT NULL CHECK(length(read_verifier)=32),operate_verifier BLOB NOT NULL CHECK(length(operate_verifier)=32),read_scope INTEGER NOT NULL CHECK(read_scope BETWEEN 1 AND 3),operate_scope INTEGER NOT NULL CHECK(operate_scope BETWEEN 1 AND 3),policy INTEGER NOT NULL CHECK(policy>0),policy_digest BLOB NOT NULL CHECK(length(policy_digest)=32),image BLOB NOT NULL CHECK(length(image)=32),attempt_cap INTEGER NOT NULL CHECK(attempt_cap BETWEEN 1 AND 2),charge_cap INTEGER NOT NULL CHECK(charge_cap BETWEEN 1 AND 2),epoch INTEGER NOT NULL CHECK(epoch>0),clock INTEGER NOT NULL CHECK(clock>=0),heartbeat INTEGER NOT NULL CHECK(heartbeat BETWEEN 0 AND clock),cancel INTEGER NOT NULL CHECK(cancel IN (0,1)),revision INTEGER NOT NULL CHECK(revision>=0)) STRICT",
	"CREATE TABLE enrollment(idx INTEGER PRIMARY KEY CHECK(idx BETWEEN 0 AND 1),peer_id BLOB NOT NULL UNIQUE CHECK(length(peer_id)=32),native INTEGER NOT NULL CHECK(native IN (0,1))) STRICT",
	"CREATE TABLE connection(idx INTEGER PRIMARY KEY REFERENCES enrollment(idx),instance BLOB NOT NULL CHECK(length(instance)=16),session BLOB NOT NULL CHECK(length(session)=16),contact INTEGER NOT NULL CHECK(contact>=0),native INTEGER NOT NULL CHECK(native IN (0,1)),draining INTEGER NOT NULL CHECK(draining IN (0,1)),stopped INTEGER NOT NULL CHECK(stopped IN (0,1)),challenge BLOB NOT NULL CHECK(length(challenge)=16)) STRICT",
	"CREATE TABLE job(id INTEGER PRIMARY KEY CHECK(id=1),job_id BLOB NOT NULL CHECK(length(job_id)=16),origin_peer BLOB NOT NULL CHECK(length(origin_peer)=32),name BLOB NOT NULL CHECK(length(name) BETWEEN 1 AND 64),head BLOB NOT NULL CHECK(length(head)<=4096),input_digest BLOB NOT NULL CHECK(length(input_digest)=32),head_digest BLOB NOT NULL CHECK(length(head_digest)=32)) STRICT",
	"CREATE TABLE request(id INTEGER PRIMARY KEY CHECK(id=1),peer_id BLOB NOT NULL CHECK(length(peer_id)=32),epoch INTEGER NOT NULL CHECK(epoch>=0),generation INTEGER NOT NULL CHECK(generation BETWEEN 0 AND 2),retry INTEGER NOT NULL CHECK(retry IN (0,1)),state INTEGER NOT NULL CHECK(state BETWEEN 0 AND 6)) STRICT",
	"CREATE TABLE attempt(attempt INTEGER PRIMARY KEY CHECK(attempt BETWEEN 1 AND 2),binding BLOB NOT NULL UNIQUE CHECK(length(binding)=252),charge INTEGER NOT NULL CHECK(charge IN (0,1)),released INTEGER NOT NULL CHECK(released IN (0,1))) STRICT",
	"CREATE TABLE dispatch(id INTEGER PRIMARY KEY CHECK(id=1),phase INTEGER NOT NULL CHECK(phase BETWEEN 0 AND 7),challenge BLOB NOT NULL CHECK(length(challenge)=16)) STRICT",
	"CREATE TABLE receipt(id INTEGER PRIMARY KEY CHECK(id=1),attempt INTEGER NOT NULL REFERENCES attempt(attempt),code INTEGER NOT NULL CHECK(code BETWEEN 0 AND 65535),digest BLOB NOT NULL CHECK(length(digest)=32),bytes BLOB NOT NULL CHECK(length(bytes) BETWEEN 1 AND 1024)) STRICT",
	"CREATE TABLE outbox(attempt INTEGER NOT NULL REFERENCES attempt(attempt),kind INTEGER NOT NULL CHECK(kind BETWEEN 1 AND 4),PRIMARY KEY(attempt,kind)) WITHOUT ROWID, STRICT",
}

lease_init_control :: proc(s: ^Lease_Store, c: ^Lease_Control) -> Error {
	if !s.transaction || !s.write || !placement.lease_invariant(&c.state) ||
	   c.state.batch.epoch != 1 || c.revision != 0 || c.identity.inode <= 0 {return .Invalid}
	db := s.handle.db
	for ddl in LEASE_CONTROL_SCHEMA {
		if e := lease_run(db, ddl); e != .None {return e}
	}
	state := &c.state
	p := &state.config
	a := &c.authority
	err := lease_write(db, "INSERT INTO control VALUES(1,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0)",
		i64(LEASE_SCHEMA_VERSION), c.identity.fingerprint[:], c.identity.device, c.identity.inode,
		p.realm[:], p.boot[:], a.read_verifier[:], a.operate_verifier[:], i64(a.read_scope), i64(a.operate_scope),
		i64(p.policy), p.policy_digest[:], p.image[:], i64(p.attempt_cap), i64(p.charge_cap),
		i64(state.batch.epoch), i64(state.now), i64(c.heartbeat), i64(state.batch.cancel))
	if err != .None {return err}
	for &enrollment, index in p.peers {
		if e := lease_write(db, "INSERT INTO enrollment VALUES(?,?,?)", i64(index), enrollment.id[:], i64(enrollment.native)); e != .None {return e}
	}
	return lease_save_control(s, c, 0)
}

lease_load_control :: proc(s: ^Lease_Store, out: ^Lease_Control) -> Error {
	if !s.transaction {return .Invalid}
	db := s.handle.db
	auth, realm, aerr := lease_authority(s)
	if aerr != .None {return aerr}
	c := Lease_Control{authority = auth}
	state := &c.state
	p := &state.config
	p.realm = realm
	row, err := lease_row(db, "SELECT fingerprint,device,inode,boot,policy,policy_digest,image,attempt_cap,charge_cap,epoch,clock,heartbeat,cancel,revision FROM control WHERE id=1")
	if err != .None {return err}
	_ = lease_bytes(&row, c.identity.fingerprint[:])
	c.identity.device = lease_integer(&row, max(i64))
	c.identity.inode = lease_integer(&row, max(i64))
	_ = lease_bytes(&row, p.boot[:])
	p.policy = u32(lease_integer(&row, i64(max(u32))))
	_ = lease_bytes(&row, p.policy_digest[:])
	_ = lease_bytes(&row, p.image[:])
	p.attempt_cap = u8(lease_integer(&row, placement.MAX_ATTEMPTS))
	p.charge_cap = u8(lease_integer(&row, placement.MAX_ATTEMPTS))
	state.batch.epoch = u32(lease_integer(&row, i64(max(u32))))
	state.now = u64(lease_integer(&row, max(i64)))
	c.heartbeat = u64(lease_integer(&row, i64(state.now)))
	state.batch.cancel = lease_integer(&row, 1) == 1
	c.revision = lease_integer(&row, max(i64))
	if e := lease_row_end(&row); e != .None {return e}
	state.batch.open, state.batch.n, state.batch.owner = true, 1, {-1, -1}
	if e := lease_load_connections(db, state); e != .None {return e}
	if e := lease_load_work(db, &c.work); e != .None {return e}
	if e := lease_load_dispatch(db, &c); e != .None {return e}
	if !lease_control_valid(&c) {return .Corrupt}
	out^ = c
	return .None
}

@(private)
lease_load_connections :: proc(db: rawptr, state: ^placement.Lease_State) -> Error {
	row, err := lease_row(db, "SELECT enrollment.idx,peer_id,enrollment.native,instance,session,contact,connection.native,draining,stopped,challenge FROM enrollment JOIN connection USING(idx) ORDER BY idx")
	if err != .None {return err}
	for &peer, index in state.peers {
		if index > 0 {
			if sqlite3_step(row.stmt) != SQLITE_ROW {
				_ = sqlite3_finalize(row.stmt)
				return .Corrupt
			}
			row.col = 0
		}
		if lease_integer(&row, 1) != i64(index) {row.valid = false}
		p := &state.config.peers[index]
		_ = lease_bytes(&row, p.id[:])
		p.native = lease_integer(&row, 1) == 1
		_ = lease_bytes(&row, peer.instance[:])
		_ = lease_bytes(&row, peer.session[:])
		peer.contact = u64(lease_integer(&row, i64(state.now)))
		peer.native = lease_integer(&row, 1) == 1
		peer.draining = lease_integer(&row, 1) == 1
		peer.stopped = lease_integer(&row, 1) == 1
		_ = lease_bytes(&row, state.drain_challenges[index][:])
	}
	return lease_row_end(&row)
}

@(private)
lease_load_work :: proc(db: rawptr, work: ^Lease_Work) -> Error {
	exists, err := scalar(db, "SELECT count(*) FROM job")
	if err != .None {return err}
	if exists == 0 {return .None}
	if exists != 1 {return .Corrupt}
	row, e := lease_row(db, "SELECT job_id,origin_peer,name,head,input_digest,head_digest FROM job WHERE id=1")
	if e != .None {return e}
	_ = lease_bytes(&row, work.id[:])
	_ = lease_bytes(&row, work.origin_peer[:])
	work.name_len = u16(lease_bytes(&row, work.name[:], false))
	work.head_len = u16(lease_bytes(&row, work.head[:], false))
	input_digest, head_digest: placement.Digest
	_ = lease_bytes(&row, input_digest[:])
	_ = lease_bytes(&row, head_digest[:])
	if final := lease_row_end(&row); final != .None {return final}
	actual, ok := lease_work_input(work)
	if !ok || actual.input_digest != input_digest || actual.head_digest != head_digest {return .Corrupt}
	return .None
}

@(private)
lease_load_dispatch :: proc(db: rawptr, c: ^Lease_Control) -> Error {
	row, err := lease_row(db, "SELECT peer_id,epoch,generation,retry,state FROM request WHERE id=1")
	if err != .None {return err}
	_ = lease_bytes(&row, c.request.peer[:])
	c.request.epoch = u32(lease_integer(&row, i64(max(u32))))
	c.request.generation = u32(lease_integer(&row, placement.MAX_ATTEMPTS))
	c.request.retry = lease_integer(&row, 1) == 1
	c.request_state = Lease_Request_State(lease_integer(&row, i64(Lease_Request_State.Capacity)))
	if e := lease_row_end(&row); e != .None {return e}

	state := &c.state
	job := &state.batch.jobs[0]
	row, err = lease_row(db, "SELECT phase,challenge FROM dispatch WHERE id=1")
	if err != .None {return err}
	job.phase = placement.Phase(lease_integer(&row, i64(placement.Phase.Exhausted)))
	_ = lease_bytes(&row, state.challenge[:])
	if e := lease_row_end(&row); e != .None {return e}

	count, e := scalar(db, "SELECT count(*) FROM attempt")
	if e != .None {return e}
	if count < 0 || count > placement.MAX_ATTEMPTS {return .Corrupt}
	state.batch.launches, state.batch.next_gen = u8(count), u32(count)
	if count > 0 {
		row, err = lease_row(db, "SELECT attempt,binding,charge,released,EXISTS(SELECT 1 FROM outbox WHERE outbox.attempt=a.attempt AND kind=1),EXISTS(SELECT 1 FROM outbox WHERE outbox.attempt=a.attempt AND kind=2),EXISTS(SELECT 1 FROM outbox WHERE outbox.attempt=a.attempt AND kind=3),EXISTS(SELECT 1 FROM outbox WHERE outbox.attempt=a.attempt AND kind=4) FROM attempt a ORDER BY attempt")
		if err != .None {return err}
		for index in 0 ..< int(count) {
			if index > 0 {
				if sqlite3_step(row.stmt) != SQLITE_ROW {
					_ = sqlite3_finalize(row.stmt)
					return .Corrupt
				}
				row.col = 0
			}
			if lease_integer(&row, placement.MAX_ATTEMPTS) != i64(index + 1) {row.valid = false}
			data: [placement.LEASE_TUPLE_BYTES]u8
			_ = lease_bytes(&row, data[:])
			attempt := &c.history[index]
			ok: bool
			attempt.tuple, ok = placement.lease_decode_tuple(data[:])
			row.valid = row.valid && ok
			attempt.charge = lease_integer(&row, 1) == 1
			attempt.released = lease_integer(&row, 1) == 1
			attempt.assign = lease_integer(&row, 1) == 1
			attempt.go = lease_integer(&row, 1) == 1
			attempt.stop = lease_integer(&row, 1) == 1
			attempt.ack = lease_integer(&row, 1) == 1
			state.charged[index] = attempt.charge
			if attempt.charge {state.batch.charges += 1}
			state.tuple = attempt.tuple
			job.b = attempt.tuple.binding
			if !attempt.released {state.batch.owner[0] = 0}
		}
		if err = lease_row_end(&row); err != .None {return err}
	}
	job.charged = state.batch.charges
	receipt_rows, rerr := scalar(db, "SELECT count(*) FROM receipt")
	if rerr != .None {return rerr}
	if receipt_rows == 0 {return .None}
	if receipt_rows != 1 {return .Corrupt}
	row, err = lease_row(db, "SELECT attempt,code,digest,bytes FROM receipt WHERE id=1")
	if err != .None {return err}
	if lease_integer(&row, placement.MAX_ATTEMPTS) != i64(job.b.attempt) {row.valid = false}
	job.code = u16(lease_integer(&row, i64(max(u16))))
	_ = lease_bytes(&row, job.digest[:])
	c.receipt.length = u16(lease_bytes(&row, c.receipt.bytes[:], false))
	job.published = 1
	return lease_row_end(&row)
}

@(private)
lease_control_valid :: proc(c: ^Lease_Control) -> bool {
	state := &c.state
	if !placement.lease_invariant(state) || c.identity.inode <= 0 || c.identity.fingerprint == {} ||
	   c.heartbeat > state.now {return false}
	input, has_job := lease_work_input(&c.work)
	if !has_job && (c.work != {} || c.request_state != .None || state.batch.launches != 0) {return false}
	if has_job {
		enrolled := false
		for peer in state.config.peers {
			if peer.id == c.work.origin_peer {enrolled = true}
		}
		if !enrolled {return false}
	}
	if (c.request_state == .None) != (c.request == {}) {return false}
	if c.request_state != .None && (!placement.lease_peer_id_valid(c.request.peer) ||
	   c.request.epoch == 0 || c.request.epoch > state.batch.epoch || c.request.generation > state.batch.next_gen) {return false}
	for &attempt, index in c.history {
		if index >= int(state.batch.launches) {
			if attempt != {} {return false}
			continue
		}
		t := &attempt.tuple
		if t.realm != state.config.realm || t.policy != state.config.policy || t.policy_digest != state.config.policy_digest ||
		   t.image != state.config.image || t.input != input ||
		   t.attempt_cap != state.config.attempt_cap || t.charge_cap != state.config.charge_cap ||
		   t.binding.attempt != u8(index + 1) || t.binding.gen != u32(index + 1) || t.binding.epoch > state.batch.epoch ||
		   attempt.charge != state.charged[index] || (attempt.go && !attempt.charge) ||
		   (attempt.released && (attempt.assign || attempt.go || attempt.stop)) {return false}
		pinned := false
		for enrollment, peer_index in state.config.peers {
			if enrollment.id == t.peer && state.peers[peer_index].instance == t.instance {pinned = true}
		}
		if !pinned || (index + 1 < int(state.batch.launches) && (!attempt.released || attempt.ack)) {return false}
	}
	job := &state.batch.jobs[0]
	if job.b.attempt != 0 {
		last := &c.history[job.b.attempt - 1]
		if last.tuple != state.tuple || last.released != (state.batch.owner[0] < 0) ||
		   (last.assign && job.phase != .Reserved) || (last.go && job.phase != .Charged) ||
		   (last.stop && !state.batch.cancel && job.phase != .Done && job.phase != .Lost) ||
		   (last.ack && job.phase != .Done) {return false}
	}
	if job.published == 1 {
		if c.receipt.length < 1 || c.receipt.length > MAX_RESULT || sha256(c.receipt.bytes[:c.receipt.length]) != job.digest {return false}
	} else if c.receipt != {} {return false}
	return true
}

lease_save_control :: proc(s: ^Lease_Store, c: ^Lease_Control, expected: i64) -> Error {
	if !s.transaction || !s.write || !lease_control_valid(c) || expected < 0 || expected == max(i64) {return .Invalid}
	db := s.handle.db
	revision, err := scalar(db, "SELECT revision FROM control WHERE id=1")
	if err != .None {return err}
	if revision != expected || c.revision != expected {return .Stale}
	state := &c.state
	job := &state.batch.jobs[0]
	err = lease_write(db, "UPDATE control SET epoch=?,clock=?,heartbeat=?,cancel=?,revision=? WHERE id=1",
		i64(state.batch.epoch), i64(state.now), i64(c.heartbeat), i64(state.batch.cancel), revision + 1)
	if err != .None {return err}
	for &peer, index in state.peers {
		err = lease_write(db, "INSERT OR REPLACE INTO connection VALUES(?,?,?,?,?,?,?,?)",
			i64(index), peer.instance[:], peer.session[:], i64(peer.contact), i64(peer.native),
			i64(peer.draining), i64(peer.stopped), state.drain_challenges[index][:])
		if err != .None {return err}
	}
	if c.work.id != {} {
		input, ok := lease_work_input(&c.work)
		if !ok {return .Invalid}
		err = lease_write(db, "INSERT OR IGNORE INTO job VALUES(1,?,?,?,?,?,?)",
			c.work.id[:], c.work.origin_peer[:], c.work.name[:c.work.name_len], c.work.head[:c.work.head_len], input.input_digest[:], input.head_digest[:])
		if err != .None {return err}
	}
	req := &c.request
	err = lease_write(db, "INSERT OR REPLACE INTO request VALUES(1,?,?,?,?,?)",
		req.peer[:], i64(req.epoch), i64(req.generation), i64(req.retry), i64(c.request_state))
	if err != .None {return err}
	if err = lease_write(db, "INSERT OR REPLACE INTO dispatch VALUES(1,?,?)", i64(job.phase), state.challenge[:]); err != .None {return err}
	for &attempt, index in c.history[:state.batch.launches] {
		binding := placement.lease_encode_tuple(&attempt.tuple)
		number := i64(index + 1)
		err = lease_write(db, "INSERT INTO attempt VALUES(?,?,?,?) ON CONFLICT(attempt) DO UPDATE SET charge=excluded.charge,released=excluded.released WHERE binding=excluded.binding AND charge<=excluded.charge AND released<=excluded.released",
			number, binding[:], i64(attempt.charge), i64(attempt.released))
		if err != .None {return err}
		changed, cerr := scalar(db, "SELECT changes()")
		if cerr != .None {return cerr}
		if changed != 1 {return .Corrupt}
		if err = lease_write(db, "DELETE FROM outbox WHERE attempt=?", number); err != .None {return err}
		pending_effects := [4]bool{attempt.assign, attempt.go, attempt.stop, attempt.ack}
		for pending, kind in pending_effects {
			if pending {
				err = lease_write(db, "INSERT INTO outbox VALUES(?,?)", number, i64(kind + 1))
				if err != .None {return err}
			}
		}
	}
	if job.published == 1 {
		err = lease_write(db, "INSERT OR IGNORE INTO receipt VALUES(1,?,?,?,?)",
			i64(job.b.attempt), i64(job.code), job.digest[:], c.receipt.bytes[:c.receipt.length])
		if err != .None {return err}
	}
	return .None
}
