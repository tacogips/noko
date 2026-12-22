package placementstore

import "core:crypto/sha2"
import placement "../placement"

// Opens the batch database. Read mode opens it read-only and never creates
// or repairs anything. Create and Write need an existing private directory.
open :: proc(path: string, mode: Mode) -> (Store, Error) {
	if len(path) == 0 || len(path) > 900 {return {}, .Invalid}
	buf: [1024]u8
	for i in 0 ..< len(path) {
		if path[i] == 0 {return {}, .Invalid}
		buf[i] = path[i]
	}
	flags: i32 = SQLITE_OPEN_READONLY
	switch mode {
	case .Create:
		flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
	case .Write:
		flags = SQLITE_OPEN_READWRITE
	case .Read:
	}
	db: rawptr
	rc := sqlite3_open_v2(cstring(raw_data(buf[:])), &db, flags, nil)
	if rc != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		err := sql_error(rc)
		if err == .None {err = .Write_Failed}
		return {}, err
	}
	// A busy lock is reported at once. The caller decides about a retry.
	_ = sqlite3_busy_timeout(db, 0)
	_ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 16384)
	if mode != .Read {
		err := run(db, "PRAGMA journal_mode=DELETE")
		if err == .None {err = run(db, "PRAGMA synchronous=FULL")}
		if err != .None {
			_ = sqlite3_close(db)
			return {}, err
		}
	}
	return Store{db = db, mode = mode}, .None
}

close :: proc(s: ^Store) {
	if s != nil && s.db != nil {
		_ = sqlite3_close(s.db)
		s.db = nil
	}
}

@(private)
sha256 :: proc(data: []u8) -> placement.Digest {
	ctx: sha2.Context_256
	out: placement.Digest
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

@(private)
abort :: proc(db: rawptr, err: Error) -> Error {
	_ = run(db, "ROLLBACK")
	return err
}

// A new batch. Writes the schema, the immutable inputs, their digests and the
// Open decision in one transaction. A root that already holds tables is refused.
create :: proc(s: ^Store, id: string, image: placement.Digest, inputs: []Input, epoch: u32) -> Error {
	if s == nil || s.db == nil || s.mode != .Create {return .Invalid}
	if len(id) < 1 || len(id) > MAX_NAME || len(inputs) < 1 || len(inputs) > placement.MAX_JOBS {return .Invalid}
	for in_ in inputs {
		if len(in_.name) < 1 || len(in_.name) > MAX_NAME || len(in_.head) > MAX_HEAD {return .Invalid}
	}
	db := s.db
	if err := run(db, "BEGIN IMMEDIATE"); err != .None {return err}
	count, err := scalar(db, "SELECT count(*) FROM sqlite_master")
	if err != .None {return abort(db, err)}
	if count != 0 {return abort(db, .Invalid)}
	ddl := [?]cstring {
		"CREATE TABLE batch(id INTEGER PRIMARY KEY CHECK(id=1), version INTEGER NOT NULL, batch_id BLOB NOT NULL, image BLOB NOT NULL, n INTEGER NOT NULL, epoch INTEGER NOT NULL, cancel INTEGER NOT NULL, next_gen INTEGER NOT NULL, launches INTEGER NOT NULL, charges INTEGER NOT NULL, revision INTEGER NOT NULL)",
		"CREATE TABLE job(idx INTEGER PRIMARY KEY, name BLOB NOT NULL, input BLOB NOT NULL, sha BLOB NOT NULL, phase INTEGER NOT NULL, slot INTEGER NOT NULL, epoch INTEGER NOT NULL, attempt INTEGER NOT NULL, gen INTEGER NOT NULL, deadline INTEGER NOT NULL, charged INTEGER NOT NULL, published INTEGER NOT NULL, code INTEGER NOT NULL, digest BLOB NOT NULL, result BLOB NOT NULL)",
		"CREATE TABLE slot(slot INTEGER PRIMARY KEY, owner INTEGER NOT NULL)",
		"CREATE TABLE outbox(idx INTEGER NOT NULL, attempt INTEGER NOT NULL, gen INTEGER NOT NULL, kind INTEGER NOT NULL, sends INTEGER NOT NULL, disposed INTEGER NOT NULL, PRIMARY KEY(idx, attempt, gen, kind))",
	}
	for sql in ddl {
		if e := run(db, sql); e != .None {return abort(db, e)}
	}
	st: placement.State
	if d, _, _ := placement.step(&st, placement.Event{kind = .Open, n = u8(len(inputs)), epoch = epoch}); d != .Opened {
		return abort(db, .Invalid)
	}
	image_copy := image
	meta := Meta{id_len = len(id), image = image_copy}
	copy(meta.id[:], id)
	stmt, e1 := prep(db, "INSERT INTO batch VALUES(1,?,?,?,?,?,0,0,0,0,0)")
	if e1 != .None {return abort(db, e1)}
	e2 := bind_i64(stmt, 1, SCHEMA_VERSION)
	if e2 == .None {e2 = bind_blob(stmt, 2, transmute([]u8)id)}
	if e2 == .None {e2 = bind_blob(stmt, 3, image_copy[:])}
	if e2 == .None {e2 = bind_i64(stmt, 4, i64(len(inputs)))}
	if e2 == .None {e2 = bind_i64(stmt, 5, i64(epoch))}
	if e2 == .None {e2 = sql_error(sqlite3_step(stmt))}
	_ = sqlite3_finalize(stmt)
	if e2 != .None {return abort(db, e2)}
	for in_, i in inputs {
		jstmt, e3 := prep(db, "INSERT INTO job VALUES(?,?,?,?,0,0,0,0,0,0,0,0,0,?,?)")
		if e3 != .None {return abort(db, e3)}
		sha := sha256(in_.head)
		zero: placement.Digest
		e3 = bind_i64(jstmt, 1, i64(i))
		if e3 == .None {e3 = bind_blob(jstmt, 2, transmute([]u8)in_.name)}
		if e3 == .None {e3 = bind_blob(jstmt, 3, in_.head)}
		if e3 == .None {e3 = bind_blob(jstmt, 4, sha[:])}
		if e3 == .None {e3 = bind_blob(jstmt, 5, zero[:])}
		if e3 == .None {e3 = bind_blob(jstmt, 6, nil)}
		if e3 == .None {e3 = sql_error(sqlite3_step(jstmt))}
		_ = sqlite3_finalize(jstmt)
		if e3 != .None {return abort(db, e3)}
	}
	if e := run(db, "INSERT INTO slot VALUES(0,-1)"); e != .None {return abort(db, e)}
	if e := run(db, "INSERT INTO slot VALUES(1,-1)"); e != .None {return abort(db, e)}
	if e := run(db, "COMMIT"); e != .None {return abort(db, e)}
	return .None
}

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (i64, Error) {
	stmt, err := prep(db, sql)
	if err != .None {return 0, err}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		fail := sql_error(rc)
		if fail == .None {fail = Error.Corrupt}
		return 0, fail
	}
	v, ok := col_i64(stmt, 0)
	if !ok {return 0, .Corrupt}
	return v, .None
}

// Loads and validates the stored batch. A state the production kernel could not
// have produced is Corrupt.
@(private)
load :: proc(db: rawptr, meta: ^Meta, st: ^placement.State) -> Error {
	st^ = {}
	stmt, err := prep(db, "SELECT version, batch_id, image, n, epoch, cancel, next_gen, launches, charges, revision FROM batch WHERE id=1")
	if err != .None {return err}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		_ = sqlite3_finalize(stmt)
		fail := sql_error(rc)
		if fail == .None {fail = Error.Corrupt}
		return fail
	}
	ok := true
	version, ok1 := col_i64(stmt, 0)
	n, ok2 := col_i64(stmt, 3)
	epoch, ok3 := col_i64(stmt, 4)
	cancel, ok4 := col_i64(stmt, 5)
	next_gen, ok5 := col_i64(stmt, 6)
	launches, ok6 := col_i64(stmt, 7)
	charges, ok7 := col_i64(stmt, 8)
	revision, ok8 := col_i64(stmt, 9)
	id_len, ok9 := col_blob(stmt, 1, meta.id[:])
	image_len, ok10 := col_blob(stmt, 2, meta.image[:])
	_ = sqlite3_finalize(stmt)
	ok = ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 && ok9 && ok10
	if !ok {return .Corrupt}
	if version != SCHEMA_VERSION {return .Version}
	if image_len != 32 || id_len < 1 || n < 1 || n > placement.MAX_JOBS || epoch < 0 || epoch > i64(max(u32)) ||
	   (cancel != 0 && cancel != 1) || next_gen < 0 || next_gen > i64(max(u32)) || launches < 0 || launches > placement.MAX_LAUNCHES ||
	   charges < 0 || charges > placement.MAX_CHARGES || revision < 0 {
		return .Corrupt
	}
	meta.id_len = id_len
	meta.revision = revision
	st.open = true
	st.n = u8(n)
	st.epoch = u32(epoch)
	st.cancel = cancel == 1
	st.next_gen = u32(next_gen)
	st.launches = u8(launches)
	st.charges = u8(charges)
	st.owner = {-1, -1}

	jstmt, jerr := prep(db, "SELECT idx, phase, slot, epoch, attempt, gen, deadline, charged, published, code, digest FROM job ORDER BY idx")
	if jerr != .None {return jerr}
	count := 0
	for {
		rc = sqlite3_step(jstmt)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {
			_ = sqlite3_finalize(jstmt)
			return sql_error(rc)
		}
		if count >= placement.MAX_JOBS {
			_ = sqlite3_finalize(jstmt)
			return .Corrupt
		}
		cols: [10]i64
		good := true
		for c in 0 ..< 10 {
			v, vok := col_i64(jstmt, i32(c))
			cols[c] = v
			good = good && vok
		}
		digest_len: int
		dok: bool
		j := &st.jobs[count]
		digest_len, dok = col_blob(jstmt, 10, j.digest[:])
		if !good || !dok || digest_len != 32 || cols[0] != i64(count) || cols[1] < 0 || cols[1] > i64(placement.Phase.Exhausted) ||
		   cols[2] < 0 || cols[2] >= placement.SLOTS || cols[3] < 0 || cols[3] > i64(max(u32)) || cols[4] < 0 || cols[4] > placement.MAX_ATTEMPTS ||
		   cols[5] < 0 || cols[5] > i64(max(u32)) || cols[6] < 0 || cols[7] < 0 || cols[7] > placement.MAX_ATTEMPTS ||
		   cols[8] < 0 || cols[8] > 1 || cols[9] < 0 || cols[9] > i64(max(u16)) {
			_ = sqlite3_finalize(jstmt)
			return .Corrupt
		}
		j.phase = placement.Phase(cols[1])
		j.b = placement.Binding {
			idx      = u8(count),
			slot     = u8(cols[2]),
			epoch    = u32(cols[3]),
			attempt  = u8(cols[4]),
			gen      = u32(cols[5]),
			deadline = u64(cols[6]),
		}
		j.charged = u8(cols[7])
		j.published = u8(cols[8])
		j.code = u16(cols[9])
		count += 1
	}
	_ = sqlite3_finalize(jstmt)
	if count != int(n) {return .Corrupt}

	sstmt, serr := prep(db, "SELECT slot, owner FROM slot ORDER BY slot")
	if serr != .None {return serr}
	slots := 0
	for {
		rc = sqlite3_step(sstmt)
		if rc == SQLITE_DONE {break}
		slot, sok1 := col_i64(sstmt, 0)
		owner, sok2 := col_i64(sstmt, 1)
		if rc != SQLITE_ROW || !sok1 || !sok2 || slots >= placement.SLOTS || slot != i64(slots) || owner < -1 || owner >= n {
			_ = sqlite3_finalize(sstmt)
			return .Corrupt
		}
		st.owner[slots] = i8(owner)
		slots += 1
	}
	_ = sqlite3_finalize(sstmt)
	if slots != placement.SLOTS || !placement.invariant(st) {return .Corrupt}
	return .None
}

@(private)
save :: proc(db: rawptr, meta: ^Meta, st: ^placement.State) -> Error {
	stmt, err := prep(db, "UPDATE batch SET epoch=?, cancel=?, next_gen=?, launches=?, charges=?, revision=? WHERE id=1")
	if err != .None {return err}
	err = bind_i64(stmt, 1, i64(st.epoch))
	if err == .None {err = bind_i64(stmt, 2, 1 if st.cancel else 0)}
	if err == .None {err = bind_i64(stmt, 3, i64(st.next_gen))}
	if err == .None {err = bind_i64(stmt, 4, i64(st.launches))}
	if err == .None {err = bind_i64(stmt, 5, i64(st.charges))}
	if err == .None {err = bind_i64(stmt, 6, meta.revision)}
	if err == .None {err = sql_error(sqlite3_step(stmt))}
	_ = sqlite3_finalize(stmt)
	if err != .None {return err}
	for i in 0 ..< int(st.n) {
		j := &st.jobs[i]
		jstmt, jerr := prep(db, "UPDATE job SET phase=?, slot=?, epoch=?, attempt=?, gen=?, deadline=?, charged=?, published=?, code=?, digest=? WHERE idx=?")
		if jerr != .None {return jerr}
		jerr = bind_i64(jstmt, 1, i64(j.phase))
		if jerr == .None {jerr = bind_i64(jstmt, 2, i64(j.b.slot))}
		if jerr == .None {jerr = bind_i64(jstmt, 3, i64(j.b.epoch))}
		if jerr == .None {jerr = bind_i64(jstmt, 4, i64(j.b.attempt))}
		if jerr == .None {jerr = bind_i64(jstmt, 5, i64(j.b.gen))}
		if jerr == .None {jerr = bind_i64(jstmt, 6, i64(j.b.deadline))}
		if jerr == .None {jerr = bind_i64(jstmt, 7, i64(j.charged))}
		if jerr == .None {jerr = bind_i64(jstmt, 8, i64(j.published))}
		if jerr == .None {jerr = bind_i64(jstmt, 9, i64(j.code))}
		if jerr == .None {jerr = bind_blob(jstmt, 10, j.digest[:])}
		if jerr == .None {jerr = bind_i64(jstmt, 11, i64(i))}
		if jerr == .None {jerr = sql_error(sqlite3_step(jstmt))}
		_ = sqlite3_finalize(jstmt)
		if jerr != .None {return jerr}
	}
	for k in 0 ..< placement.SLOTS {
		sstmt, serr := prep(db, "UPDATE slot SET owner=? WHERE slot=?")
		if serr != .None {return serr}
		serr = bind_i64(sstmt, 1, i64(st.owner[k]))
		if serr == .None {serr = bind_i64(sstmt, 2, i64(k))}
		if serr == .None {serr = sql_error(sqlite3_step(sstmt))}
		_ = sqlite3_finalize(sstmt)
		if serr != .None {return serr}
	}
	return .None
}

@(private)
outbox_reserve :: proc(db: rawptr, idx, attempt: u8, gen: u32, kind: Outbox_Kind) -> Error {
	stmt, err := prep(db, "INSERT OR IGNORE INTO outbox VALUES(?,?,?,?,0,0)")
	if err != .None {return err}
	err = bind_i64(stmt, 1, i64(idx))
	if err == .None {err = bind_i64(stmt, 2, i64(attempt))}
	if err == .None {err = bind_i64(stmt, 3, i64(gen))}
	if err == .None {err = bind_i64(stmt, 4, i64(kind))}
	if err == .None {err = sql_error(sqlite3_step(stmt))}
	_ = sqlite3_finalize(stmt)
	if err != .None {return err}
	stmt2, err2 := prep(db, "SELECT count(*) FROM outbox WHERE kind=?")
	if err2 != .None {return err2}
	defer _ = sqlite3_finalize(stmt2)
	err2 = bind_i64(stmt2, 1, i64(kind))
	if err2 != .None {return err2}
	if sqlite3_step(stmt2) != SQLITE_ROW {return .Corrupt}
	n, ok := col_i64(stmt2, 0)
	if !ok {return .Corrupt}
	if n > MAX_OUTBOX {return .Full}
	return .None
}

// Applies one event under the batch write lock. The stored state is loaded and
// validated, the production `step` decides, and the next state, its receipt
// bytes and the outbox entries it owes are written in the same transaction. A
// refused, fenced or duplicate event leaves the file untouched. Published needs
// the exact result bytes whose SHA-256 is the event digest. A negative
// `expect_revision` skips the revision check. After an Error other than
// Invalid or Stale the commit is uncertain and the caller rereads before retry.
apply :: proc(s: ^Store, ev: placement.Event, result: []u8, expect_revision: i64) -> (placement.Decision, placement.Effect, placement.Binding, Error) {
	if s == nil || s.db == nil || s.mode != .Write {return .Invalid, .None, {}, .Invalid}
	db := s.db
	if err := run(db, "BEGIN IMMEDIATE"); err != .None {return .Invalid, .None, {}, err}
	meta: Meta
	st: placement.State
	if err := load(db, &meta, &st); err != .None {return .Invalid, .None, {}, abort(db, err)}
	if expect_revision >= 0 && meta.revision != expect_revision {return .Invalid, .None, {}, abort(db, .Stale)}
	before := st
	d, e, b := placement.step(&st, ev)
	if d == .Published {
		if len(result) < 1 || len(result) > MAX_RESULT || sha256(result) != ev.digest {
			return .Invalid, .None, {}, abort(db, .Invalid)
		}
	}
	if st != before {
		meta.revision += 1
		if err := save(db, &meta, &st); err != .None {return d, e, b, abort(db, err)}
		if d == .Published {
			stmt, err := prep(db, "UPDATE job SET result=? WHERE idx=?")
			if err != .None {return d, e, b, abort(db, err)}
			err = bind_blob(stmt, 1, result)
			if err == .None {err = bind_i64(stmt, 2, i64(b.idx))}
			if err == .None {err = sql_error(sqlite3_step(stmt))}
			_ = sqlite3_finalize(stmt)
			if err != .None {return d, e, b, abort(db, err)}
		}
	}
	if e == .Ack {
		if err := outbox_reserve(db, b.idx, b.attempt, b.gen, .Ack); err != .None {return d, e, b, abort(db, err)}
	}
	if e == .Send_Stop {
		for k in 0 ..< placement.SLOTS {
			o := st.owner[k]
			if o >= 0 {
				jb := st.jobs[o].b
				if err := outbox_reserve(db, jb.idx, jb.attempt, jb.gen, .Stop); err != .None {return d, e, b, abort(db, err)}
			}
		}
	}
	if d == .Stop_Freed || d == .Cancelled_Job || d == .Retry_Queued || d == .Exhausted_Job {
		stmt, err := prep(db, "UPDATE outbox SET disposed=1 WHERE idx=? AND attempt=? AND gen=? AND kind=1")
		if err != .None {return d, e, b, abort(db, err)}
		err = bind_i64(stmt, 1, i64(b.idx))
		if err == .None {err = bind_i64(stmt, 2, i64(b.attempt))}
		if err == .None {err = bind_i64(stmt, 3, i64(b.gen))}
		if err == .None {err = sql_error(sqlite3_step(stmt))}
		_ = sqlite3_finalize(stmt)
		if err != .None {return d, e, b, abort(db, err)}
	}
	if err := run(db, "COMMIT"); err != .None {return d, e, b, abort(db, err)}
	return d, e, b, .None
}

// A consistent snapshot of the batch. Works in every mode and writes nothing.
snapshot :: proc(s: ^Store) -> (Snapshot, Error) {
	if s == nil || s.db == nil {return {}, .Invalid}
	db := s.db
	if err := run(db, "BEGIN"); err != .None {return {}, err}
	snap: Snapshot
	err := load(db, &snap.meta, &snap.state)
	if err == .None {
		stop, e1 := scalar(db, "SELECT count(*) FROM outbox WHERE kind=1 AND disposed=0")
		ack, e2 := scalar(db, "SELECT count(*) FROM outbox WHERE kind=2 AND disposed=0")
		if e1 != .None {err = e1} else if e2 != .None {err = e2}
		snap.pending_stop = int(stop)
		snap.pending_ack = int(ack)
	}
	_ = run(db, "ROLLBACK")
	if err != .None {return {}, err}
	return snap, .None
}

// The immutable input of one job. Copies the name and head into caller storage.
input :: proc(s: ^Store, idx: int, name: []u8, head: []u8) -> (name_len: int, head_len: int, sha: placement.Digest, err: Error) {
	if s == nil || s.db == nil || idx < 0 || idx >= placement.MAX_JOBS {return 0, 0, {}, .Invalid}
	stmt, perr := prep(s.db, "SELECT name, input, sha FROM job WHERE idx=?")
	if perr != .None {return 0, 0, {}, perr}
	defer _ = sqlite3_finalize(stmt)
	if berr := bind_i64(stmt, 1, i64(idx)); berr != .None {return 0, 0, {}, berr}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		miss := sql_error(rc)
		if rc == SQLITE_DONE {miss = Error.Missing}
		return 0, 0, {}, miss
	}
	nl, ok1 := col_blob(stmt, 0, name)
	hl, ok2 := col_blob(stmt, 1, head)
	sl, ok3 := col_blob(stmt, 2, sha[:])
	if !ok1 || !ok2 || !ok3 || sl != 32 {return 0, 0, {}, .Corrupt}
	if sha256(head[:hl]) != sha {return 0, 0, {}, .Corrupt}
	return nl, hl, sha, .None
}

// The selected receipt bytes of a done job. A digest mismatch is Corrupt.
receipt_bytes :: proc(s: ^Store, idx: int, out: []u8) -> (int, Error) {
	if s == nil || s.db == nil || idx < 0 || idx >= placement.MAX_JOBS {return 0, .Invalid}
	stmt, perr := prep(s.db, "SELECT result, digest FROM job WHERE idx=? AND published=1")
	if perr != .None {return 0, perr}
	defer _ = sqlite3_finalize(stmt)
	if berr := bind_i64(stmt, 1, i64(idx)); berr != .None {return 0, berr}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		miss := sql_error(rc)
		if rc == SQLITE_DONE {miss = Error.Missing}
		return 0, miss
	}
	got, ok1 := col_blob(stmt, 0, out)
	digest: placement.Digest
	dl, ok2 := col_blob(stmt, 1, digest[:])
	if !ok1 || !ok2 || dl != 32 || got < 1 || sha256(out[:got]) != digest {return 0, .Corrupt}
	return got, .None
}

// Outstanding outbox entries in key order. Returns the count copied.
outbox_pending :: proc(s: ^Store, out: []Outbox_Entry) -> (int, Error) {
	if s == nil || s.db == nil {return 0, .Invalid}
	stmt, err := prep(s.db, "SELECT idx, attempt, gen, kind, sends FROM outbox WHERE disposed=0 ORDER BY idx, attempt, gen, kind")
	if err != .None {return 0, err}
	defer _ = sqlite3_finalize(stmt)
	n := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {return n, sql_error(rc)}
		if n >= len(out) {return n, .Full}
		i, o1 := col_i64(stmt, 0)
		a, o2 := col_i64(stmt, 1)
		g, o3 := col_i64(stmt, 2)
		k, o4 := col_i64(stmt, 3)
		c, o5 := col_i64(stmt, 4)
		if !(o1 && o2 && o3 && o4 && o5) || i < 0 || i >= placement.MAX_JOBS || a < 0 || a > placement.MAX_ATTEMPTS ||
		   g < 0 || g > i64(max(u32)) || (k != 1 && k != 2) || c < 0 || c > 255 {
			return n, .Corrupt
		}
		out[n] = Outbox_Entry{idx = u8(i), attempt = u8(a), gen = u32(g), kind = Outbox_Kind(k), sends = u8(c)}
		n += 1
	}
	return n, .None
}

@(private)
outbox_update :: proc(s: ^Store, e: Outbox_Entry, sql: cstring) -> Error {
	if s == nil || s.db == nil || s.mode != .Write {return .Invalid}
	stmt, err := prep(s.db, sql)
	if err != .None {return err}
	err = bind_i64(stmt, 1, i64(e.idx))
	if err == .None {err = bind_i64(stmt, 2, i64(e.attempt))}
	if err == .None {err = bind_i64(stmt, 3, i64(e.gen))}
	if err == .None {err = bind_i64(stmt, 4, i64(e.kind))}
	if err == .None {err = sql_error(sqlite3_step(stmt))}
	_ = sqlite3_finalize(stmt)
	return err
}

// Counts one send of an entry, capped at 255.
outbox_sent :: proc(s: ^Store, e: Outbox_Entry) -> Error {
	return outbox_update(s, e, "UPDATE outbox SET sends=min(sends+1,255) WHERE idx=? AND attempt=? AND gen=? AND kind=?")
}

// Records a durable matching disposition. The row stays as deduplication evidence.
outbox_dispose :: proc(s: ^Store, e: Outbox_Entry) -> Error {
	return outbox_update(s, e, "UPDATE outbox SET disposed=1 WHERE idx=? AND attempt=? AND gen=? AND kind=?")
}
