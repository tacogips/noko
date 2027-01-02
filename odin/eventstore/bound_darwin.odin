#+build darwin
package eventstore

// The opt-in version 2 ledger. It keeps the R5 phases and receipts and adds
// immutable source bindings, one pinned private directory per sink, a durable
// attempt history written before any effect, a revision on every committed
// event change and persisted reconciliation decisions. Every pure verdict
// comes from odin/eventstore/policy. This file turns each verdict into one
// checked effect while holding the exclusive store lock.
//
// The only effect is the exclusive creation of the final token leaf by
// linkat. An attempt is issued, staged, armed in its own commit and only then
// linked, all by one owner that keeps the lock for the whole span. A retry is
// possible only when every generation is provably unarmed.

import "base:runtime"
import "core:crypto"
import "core:crypto/sha2"
import "core:math/rand"
import "core:sys/posix"
import policy "./policy"

// Store identity that frames are bound to. It is derived from the secret
// authority and never reveals it.
@(private)
derive_store_id :: proc(authority: [16]u8) -> [TOKEN_LEN]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko-event-store-1"))
	auth := authority
	sha2.update(&ctx, auth[:])
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	out: [TOKEN_LEN]u8
	for i in 0 ..< 16 {
		out[2 * i] = hex[digest[i] >> 4]
		out[2 * i + 1] = hex[digest[i] & 15]
	}
	return out
}

// Creates a version 2 ledger in an empty private directory and binds every
// source to its sink and policy for good. The list is validated first.
store_init_bound :: proc(root, instance: string, bindings: []Binding) -> Error {
	if len(bindings) == 0 {
		return .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, instance, .Init, bindings); e != .None {
		return e
	}
	close_handle(&h)
	return .None
}

// Format of an existing store. Read only.
store_format :: proc(root, instance: string) -> (format: Format, err: Error) {
	h: Handle
	if e := open_handle(&h, root, instance, .Read); e != .None {
		return .Legacy_V1, e
	}
	defer close_handle(&h)
	return h.format, .None
}

@(private)
init_schema_bound :: proc(h: ^Handle, instance: string) -> Error {
	if e := sql_execute(h.db, "BEGIN IMMEDIATE"); e != .None {
		return e
	}
	done := false
	defer if !done {
		_ = sql_execute(h.db, "ROLLBACK")
	}
	for statement in SCHEMA_BOUND {
		if e := sql_execute(h.db, statement); e != .None {
			return e
		}
	}
	half := rand.uint64(crypto.random_generator())
	other := rand.uint64(crypto.random_generator())
	for i in 0 ..< 8 {
		h.authority[i] = u8(half >> (u64(i) * 8))
		h.authority[8 + i] = u8(other >> (u64(i) * 8))
	}
	args := []Arg{h.authority[:], instance}
	if e := sql_write(h.db, "INSERT INTO meta(singleton,authority,instance,version,next_row,next_generation) VALUES(1,?1,?2,2,1,1)", args, 1); e != .None {
		return e
	}
	// Pin the private directory of every sink that a source uses.
	for tag in policy.SINKS {
		used := false
		for b in h.init_bindings {
			if b.sink == tag {
				used = true
			}
		}
		if !used {
			continue
		}
		dir := policy.sink_dir(tag)
		l: Leaf
		if ev_mkdirat(h.sink_fd, leaf_of(&l, dir), 0o700) != 0 {
			return .Storage
		}
		dfd, derr := open_private_dir_fix(h.sink_fd, dir)
		if derr != .None {
			return derr
		}
		s: posix.stat_t
		stat_ok := posix.fstat(posix.FD(dfd), &s) == .OK
		synced := sync_fd(dfd)
		ev_close(dfd)
		if !stat_ok || !synced {
			return .Storage
		}
		pin := []Arg{policy.sink_name(tag), dir, i64(u64(s.st_dev)), i64(u64(s.st_ino))}
		if e := sql_write(h.db, "INSERT INTO sinks(sink,dir,dev,ino) VALUES(?1,?2,?3,?4)", pin, 1); e != .None {
			return e
		}
	}
	if !sync_fd(h.sink_fd) {
		return .Storage
	}
	for b in h.init_bindings {
		row := []Arg{b.source, policy.sink_name(b.sink), i64(b.mode)}
		if e := sql_write(h.db, "INSERT INTO bindings(source,sink,mode) VALUES(?1,?2,?3)", row, 1); e != .None {
			return e
		}
	}
	if e := sql_execute(h.db, "PRAGMA application_id=1313555798"); e != .None {
		return e
	}
	scratch: [ID_MAX]u8
	auth: [16]u8
	if _, e := sql_validate_bound(h.db, scratch[:], &auth); e != .None {
		return e
	}
	if e := sql_execute(h.db, "COMMIT"); e != .None {
		return e
	}
	done = true
	copy(h.instance[:], instance)
	h.instance_len = len(instance)
	h.format = .Bound_V2
	h.store_id = derive_store_id(h.authority)
	return .None
}

@(private)
Binding_Info :: struct {
	found: bool,
	sink:  policy.Sink,
	mode:  policy.Source_Policy,
}

@(private)
load_binding :: proc(h: ^Handle, source: string) -> (info: Binding_Info, err: Error) {
	stmt, perr := sql_prepare(h.db, "SELECT sink, mode FROM bindings WHERE source=?1")
	if perr != .None {
		return {}, perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{source}); e != .None {
		return {}, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return {}, .None
	}
	if rc != SQLITE_ROW {
		return {}, sql_error(rc)
	}
	text: [32]u8
	n, ok := column_text(stmt, 0, text[:])
	sink, sink_ok := policy.parse_sink(string(text[:n]))
	if !ok || !sink_ok || !column_is_int(stmt, 1) {
		return {}, .Corrupt
	}
	mode := sqlite3_column_int64(stmt, 1)
	if mode < 0 || mode > 1 {
		return {}, .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return {}, .Corrupt
	}
	return Binding_Info{found = true, sink = sink, mode = policy.Source_Policy(mode)}, .None
}

@(private)
load_bound_row :: proc(h: ^Handle, source, event: string, row: ^Row, payload: []u8) -> Error {
	row^ = {}
	stmt, perr := sql_prepare(
		h.db,
		"SELECT e.row_id, e.position, e.phase, e.published, e.generation, e.token, e.payload, e.sink, (SELECT receipt_id FROM receipts r WHERE r.row_id=e.row_id), e.revision, e.waiting, e.quarantined, e.fault, b.sink FROM events e JOIN bindings b ON b.source=e.source WHERE e.source=?1 AND e.event_id=?2",
	)
	if perr != .None {
		return perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{source, event}); e != .None {
		return e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	if rc != SQLITE_ROW {
		return sql_error(rc)
	}
	for c in ([?]i32{0, 1, 2, 3, 4, 9, 10, 11, 12}) {
		if !column_is_int(stmt, c) {
			return .Corrupt
		}
	}
	phase_raw := sqlite3_column_int64(stmt, 2)
	published := sqlite3_column_int64(stmt, 3)
	waiting := sqlite3_column_int64(stmt, 10)
	quarantined := sqlite3_column_int64(stmt, 11)
	fault_raw := sqlite3_column_int64(stmt, 12)
	if phase_raw < 0 || phase_raw > 3 || published < 0 || published > 1 || waiting < 0 || waiting > 1 || quarantined < 0 || quarantined > 1 {
		return .Corrupt
	}
	if fault_raw < 0 || fault_raw > i64(max(Error)) {
		return .Corrupt
	}
	row.row_id = sqlite3_column_int64(stmt, 0)
	row.position = sqlite3_column_int64(stmt, 1)
	row.phase = Phase(phase_raw)
	row.published = published == 1
	row.generation = sqlite3_column_int64(stmt, 4)
	row.revision = sqlite3_column_int64(stmt, 9)
	row.waiting = waiting == 1
	row.quarantined = quarantined == 1
	row.fault = Error(fault_raw)
	tn, tok := column_text(stmt, 5, row.token[:])
	if !tok || tn != TOKEN_LEN || !policy.valid_token(string(row.token[:])) {
		return .Corrupt
	}
	pn, pok := column_blob(stmt, 6, payload)
	if !pok {
		return .Corrupt
	}
	row.payload_len = pn
	own: [32]u8
	bound: [32]u8
	on, ook := column_text(stmt, 7, own[:])
	bn, bok := column_text(stmt, 13, bound[:])
	sink, sink_ok := policy.parse_sink(string(own[:on]))
	row.sink = sink
	row.binding_ok = ook && bok && sink_ok && string(own[:on]) == string(bound[:bn])
	if column_is_int(stmt, 8) {
		row.receipt = sqlite3_column_int64(stmt, 8)
		row.has_receipt = true
	} else if sqlite3_column_type(stmt, 8) != SQLITE_NULL_TYPE {
		return .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	row.found = true
	return .None
}

// Adds the version 2 fields to a snapshot that fill already built.
@(private)
fill_bound :: proc(h: ^Handle, s: ^Snapshot, row: ^Row) -> Error {
	s.bound = true
	s.sink = policy.sink_name(row.sink)
	s.revision = row.revision
	s.generation = row.generation
	s.quarantined = row.quarantined
	s.waiting = row.waiting
	s.fault = row.fault
	if row.generation == 0 {
		return .None
	}
	state: [2]i64
	found, e := sql_ints(h.db, "SELECT armed, outcome FROM attempts WHERE generation=?1 AND row_id=?2", []Arg{row.generation, row.row_id}, state[:])
	if e != .None {
		return e
	}
	if !found || state[0] < 0 || state[0] > 1 || state[1] < 0 || state[1] > 2 {
		return .Corrupt
	}
	s.armed = state[0] == 1
	s.outcome = Attempt_Outcome(state[1] + 1)
	return .None
}

@(private)
keep_with :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, e: Error, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	fill_keep(h, &snap, ident, row, payload, allocator)
	return snap, e
}

// Receive for a bound store. Same shape as the R5 receive with the binding,
// the queue rule and the quarantine block added.
@(private)
receive_bound :: proc(h: ^Handle, req: Receive_Request, env: policy.Envelope, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	bind, berr := load_binding(h, req.source)
	if berr != .None {
		return {}, berr
	}
	if !bind.found {
		return {}, .Unbound_Source
	}
	if e := begin(h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_bound_row(h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	cursor, cerr := source_cursor(h, req.source)
	if cerr != .None {
		return {}, cerr
	}
	facts := policy.Bound_Receive_Facts {
		cursor    = cursor,
		mode      = bind.mode,
		key_found = row.found,
	}
	if row.found {
		facts.key_same = row.position == req.position && row.binding_ok && row.sink == bind.sink && string(stored[:row.payload_len]) == string(env.payload)
	} else {
		held, herr := count_where(h, "SELECT count(*) FROM events WHERE source=?1 AND position=?2", []Arg{req.source, req.position})
		if herr != .None {
			return {}, herr
		}
		facts.position_held = held
	}
	queries := [?]cstring {
		"SELECT count(*) FROM events WHERE source=?1 AND phase<3 AND waiting=0",
		"SELECT count(*) FROM events WHERE source=?1 AND waiting=1",
		"SELECT count(*) FROM events WHERE source=?1 AND quarantined=1",
	}
	flags: [3]bool
	for q, i in queries {
		v, qerr := count_where(h, q, []Arg{req.source})
		if qerr != .None {
			return {}, qerr
		}
		flags[i] = v
	}
	facts.head, facts.waiter, facts.quarantined = flags[0], flags[1], flags[2]

	verdict := policy.bound_receive_decide(req.position, facts)
	switch verdict {
	case .Invalid:
		return {}, .Invalid_Input
	case .Conflict:
		return {}, .Conflict
	case .Overlap:
		return {}, .Overlap
	case .Gap:
		return {}, .Gap
	case .Exhausted:
		return {}, .Exhausted
	case .Quarantined:
		return {}, .Quarantined
	case .Duplicate:
		if e := fill(h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Accept, .Accept_Waiting:
	}
	waiting := verdict == .Accept_Waiting

	if fault("receive-write") {
		return {}, .Full
	}
	next, found, nerr := sql_int(h.db, "SELECT next_row FROM meta WHERE singleton=1", nil)
	if nerr != .None || !found || next < 1 || next == max(i64) {
		return {}, .Corrupt if nerr == .None else nerr
	}
	if e := sql_write(h.db, "UPDATE meta SET next_row=?1 WHERE singleton=1 AND next_row=?2", []Arg{next + 1, next}, 1); e != .None {
		return {}, e
	}
	has_source, serr := count_where(h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{req.source})
	if serr != .None {
		return {}, serr
	}
	if !has_source {
		if e := sql_write(h.db, "INSERT INTO sources(source,cursor) VALUES(?1,0)", []Arg{req.source}, 1); e != .None {
			return {}, e
		}
	}
	token := derive_token(h.authority, next, req.ident, req.position)
	insert := []Arg{next, req.source, req.event, req.position, env.payload, policy.sink_name(bind.sink), string(token[:]), i64(1) if waiting else i64(0)}
	if e := sql_write(
		h.db,
		"INSERT INTO events(row_id,source,event_id,position,payload,sink,token,phase,published,generation,revision,waiting,quarantined,fault) VALUES(?1,?2,?3,?4,?5,?6,?7,0,0,0,1,?8,0,0)",
		insert,
		1,
	); e != .None {
		return {}, e
	}
	if e := commit(h, "commit-receive"); e != .None {
		// An ambiguous outcome is inspected before anything is reported.
		finished = true
		if !commit_ended(h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, req.source, req.event, &check, scratch[:]) != .None || !check.found || check.position != req.position || check.sink != bind.sink || string(scratch[:check.payload_len]) != string(env.payload) {
			return {}, e
		}
		row = check
		copy(stored[:], scratch[:check.payload_len])
	} else {
		finished = true
		row = Row {
			found       = true,
			row_id      = next,
			position    = req.position,
			phase       = .Pending,
			token       = token,
			binding_ok  = true,
			payload_len = len(env.payload),
			revision    = 1,
			waiting     = waiting,
			sink        = bind.sink,
		}
		copy(stored[:], env.payload)
	}
	_ = fault("receive-committed")
	if e := fill(h, &snap, req.ident, &row, stored[:], false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

// Frame of the current generation of a bound event.
@(private)
bound_frame :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, out: []u8) -> (int, bool) {
	return policy.frame_write_v2(
		out,
		policy.Frame_Fields_V2 {
			store = string(h.store_id[:]),
			sink = policy.sink_name(row.sink),
			generation = row.generation,
			base = policy.Frame_Fields {
				token = string(row.token[:]),
				instance = ident.instance,
				source = ident.source,
				event = ident.event,
				position = row.position,
				payload = payload[:row.payload_len],
			},
		},
	)
}

// Opens the pinned private directory of a sink and checks it against the
// identity recorded at init.
@(private)
open_bound_sink :: proc(h: ^Handle, tag: policy.Sink) -> (fd: i32, err: Error) {
	if h.sink_fd < 0 {
		return -1, .Unsafe_Store
	}
	pin: [2]i64
	found, qerr := sql_ints(h.db, "SELECT dev, ino FROM sinks WHERE sink=?1 AND dir=?2", []Arg{policy.sink_name(tag), policy.sink_dir(tag)}, pin[:])
	if qerr != .None {
		return -1, qerr
	}
	if !found {
		return -1, .Corrupt
	}
	dfd, derr := open_private_dir(h.sink_fd, policy.sink_dir(tag))
	if derr != .None {
		return -1, derr
	}
	s: posix.stat_t
	if posix.fstat(posix.FD(dfd), &s) != .OK || i64(u64(s.st_dev)) != pin[0] || i64(u64(s.st_ino)) != pin[1] {
		ev_close(dfd)
		return -1, .Unsafe_Store
	}
	return dfd, .None
}

// True when the root, the sink directory name and the held descriptor still
// agree with the pins. Called immediately before the link.
@(private)
sink_still_pinned :: proc(h: ^Handle, tag: policy.Sink, held: i32) -> bool {
	if root_bound(h) != .None {
		return false
	}
	again, err := open_bound_sink(h, tag)
	if err != .None {
		return false
	}
	defer ev_close(again)
	a, b: posix.stat_t
	if posix.fstat(posix.FD(again), &a) != .OK || posix.fstat(posix.FD(held), &b) != .OK {
		return false
	}
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
stage_name :: proc(buf: ^[TOKEN_LEN + 8]u8, token: string) -> string {
	n := copy(buf[:], ".stage-")
	n += copy(buf[n:], token)
	return string(buf[:n])
}

@(private)
remove_stage :: proc(dir: i32, stage: string) {
	l: Leaf
	_ = ev_unlinkat(dir, leaf_of(&l, stage), 0)
}

@(private)
Leaf_State :: enum u8 {
	Absent,
	Present,
	Unknown,
}

// Absent only on ENOENT. Every other failure is unknown.
@(private)
probe_leaf :: proc(dir: i32, name: string) -> Leaf_State {
	exists, ok := leaf_exists(dir, name)
	if !ok {
		return .Unknown
	}
	return .Present if exists else .Absent
}

@(private)
Inspection :: struct {
	evidence: policy.Evidence,
	known:    bool,
	stage:    bool,
}

// Looks at the final leaf of a token below a pinned sink directory. Absence
// counts only when ENOENT repeats. I/O errors, partial reads, unexpected links
// and unreadable objects are unknown. With repair the one known staging link
// of the same inode may be removed and the publication is synced. Without it
// nothing is changed.
@(private)
inspect_sink :: proc(dir: i32, token: string, frame: []u8, repair: bool) -> Inspection {
	out := Inspection {
		evidence = .Missing,
	}
	if len(frame) > policy.FRAME_MAX {
		return out
	}
	stage_buf: [TOKEN_LEN + 8]u8
	stage := stage_name(&stage_buf, token)
	final_state := probe_leaf(dir, token)
	stage_state := probe_leaf(dir, stage)
	if final_state == .Unknown || stage_state == .Unknown {
		return out
	}
	out.stage = stage_state == .Present
	if final_state == .Absent {
		out.known = probe_leaf(dir, token) == .Absent
		return out
	}
	fd, _ := open_leaf(dir, token, O_RDONLY)
	if fd < 0 {
		return out
	}
	defer ev_close(fd)
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return out
	}
	repairable := false
	if s.st_nlink == 2 && out.stage {
		other: posix.stat_t
		l: Leaf
		if posix.fstatat(posix.FD(dir), leaf_of(&l, stage), &other, {.SYMLINK_NOFOLLOW}) == .OK && other.st_ino == s.st_ino && other.st_dev == s.st_dev {
			repairable = true
		}
	}
	if s.st_nlink != 1 && !(repair && repairable) {
		return out
	}
	mode := transmute(u16)s.st_mode
	if !posix.S_ISREG(s.st_mode) || s.st_uid != posix.geteuid() || mode & 0o7777 != 0o600 || i64(s.st_size) != i64(len(frame)) {
		out.evidence, out.known = .Mismatch, true
		return out
	}
	read_buf: [policy.FRAME_MAX]u8
	n, too_big, read_ok := read_all(fd, read_buf[:len(frame)])
	if !read_ok {
		return out
	}
	if too_big || n != len(frame) || string(read_buf[:n]) != string(frame) {
		out.evidence, out.known = .Mismatch, true
		return out
	}
	out.evidence = .Verified
	if repair {
		if repairable {
			remove_stage(dir, stage)
			out.stage = probe_leaf(dir, stage) != .Absent
			// The removal and the single remaining link are confirmed.
			left: posix.stat_t
			if out.stage || posix.fstat(posix.FD(fd), &left) != .OK || left.st_nlink != 1 {
				return out
			}
		}
		if !sync_fd(fd) || !sync_fd(dir) {
			return out
		}
	}
	out.known = true
	return out
}

@(private)
History :: struct {
	attempts:  i64,
	armed:     i64,
	published: i64,
	open:      i64,
	latest:    i64,
}

@(private)
load_history :: proc(h: ^Handle, row_id: i64) -> (hist: History, err: Error) {
	vals: [5]i64
	found, e := sql_ints(
		h.db,
		"SELECT count(*), coalesce(sum(armed),0), coalesce(sum(outcome=1),0), coalesce(sum(closed=0),0), coalesce(max(generation),0) FROM attempts WHERE row_id=?1",
		[]Arg{row_id},
		vals[:],
	)
	if e != .None || !found {
		return {}, .Corrupt if e == .None else e
	}
	return History{vals[0], vals[1], vals[2], vals[3], vals[4]}, .None
}

// Whether the newest attempt is durably armed. known is false when the
// history cannot be read.
@(private)
attempt_armed :: proc(h: ^Handle, row: ^Row) -> (armed: bool, known: bool) {
	v: [1]i64
	found, e := sql_ints(h.db, "SELECT armed FROM attempts WHERE generation=?1 AND row_id=?2", []Arg{row.generation, row.row_id}, v[:])
	if e != .None || !found || v[0] < 0 || v[0] > 1 {
		return false, false
	}
	return v[0] == 1, true
}

// Closes the open attempt of an issued event as uncertain and records the
// first fault. The expected row and revision must still match.
@(private)
mark_uncertain :: proc(h: ^Handle, ident: Ident, row: ^Row, cause: Error) -> Error {
	if row.revision == max(i64) {
		return .Exhausted
	}
	if e := begin(h); e != .None {
		return e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	if e := sql_write(
		h.db,
		"UPDATE attempts SET outcome=2, closed=1, fault=?1 WHERE generation=?2 AND row_id=?3 AND outcome=0",
		[]Arg{i64(cause), row.generation, row.row_id},
		1,
	); e != .None {
		return e
	}
	if e := sql_write(
		h.db,
		"UPDATE events SET phase=2, revision=?1, fault=CASE WHEN fault=0 THEN ?2 ELSE fault END WHERE row_id=?3 AND phase=1 AND generation=?4 AND revision=?5",
		[]Arg{next, i64(cause), row.row_id, row.generation, row.revision},
		1,
	); e != .None {
		return e
	}
	if e := commit(h, "commit-uncertain"); e != .None {
		finished = true
		if !commit_ended(h) {
			return e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.phase != .Uncertain || check.revision != next {
			return e
		}
	}
	finished = true
	row.phase = .Uncertain
	row.revision = next
	if row.fault == .None {
		row.fault = cause
	}
	return .None
}

// Reports an uncertain result. Marking is best effort. If it fails the next
// locked writer classifies the abandoned issue.
@(private)
settle_uncertain :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, cause: Error, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	_ = mark_uncertain(h, ident, row, cause)
	if transaction_open(h) {
		return {}, .Uncertain
	}
	fill_keep(h, &snap, ident, row, payload, allocator)
	return snap, .Uncertain
}

@(private)
gate_error :: proc(row: ^Row, sink: string, revision: i64, authorized: bool, why: Error, repeat: bool) -> Error {
	verdict := policy.bound_gate(
		policy.Gate_Facts {
			authorized = authorized,
			revision_ok = repeat || revision == row.revision,
			sink_ok = sink == policy.sink_name(row.sink),
			quarantined = row.quarantined,
			waiting = row.waiting,
		},
	)
	switch verdict {
	case .Refuse:
		return why
	case .Stale:
		return .Stale_Revision
	case .Wrong_Sink:
		return .Wrong_Sink
	case .Quarantined:
		return .Quarantined
	case .Not_Head:
		return .Not_Head
	case .Pass:
		return .None
	}
	return .Corrupt
}

@(private)
bound_request_ok :: proc(req: Bound_Request) -> bool {
	return authority_valid(req.auth) && req.revision > 0 && policy.valid_id(req.sink)
}

// Publishes the frame of a pending head once. Requires the current revision
// and sink. A bound store never accepts the R5 deliver.
deliver_bound :: proc(root: string, req: Bound_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !bound_request_ok(req) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.format != .Bound_V2 {
		return {}, .Unsupported
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_row(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req.auth)
	if authorized {
		if e := retire_journal(&h); e != .None {
			return {}, e
		}
	}
	repeat := row.phase == .Confirmed || (row.phase == .Issued && row.published)
	if gerr := gate_error(&row, req.sink, req.revision, authorized, why, repeat); gerr != .None {
		if !authorized {
			return {}, gerr
		}
		return keep_with(&h, req.ident, &row, stored[:], gerr, allocator)
	}
	verdict := policy.deliver_decide(
		policy.Deliver_Facts{phase = row.phase, published = row.published, authorized = authorized, cancelled = cancel_requested()},
	)
	switch verdict {
	case .Refuse:
		return {}, why
	case .Cancel:
		return keep_with(&h, req.ident, &row, stored[:], .Cancelled, allocator)
	case .Confirmed, .Awaiting_Ack:
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Blocked:
		return keep_with(&h, req.ident, &row, stored[:], .Uncertain, allocator)
	case .Mark_Uncertain:
		// The owner is gone and nothing proves publication. Never publish again.
		if e := mark_uncertain(&h, req.ident, &row, .Owner_Lost); e != .None {
			return {}, e
		}
		return keep_with(&h, req.ident, &row, stored[:], .Uncertain, allocator)
	case .Issue:
		return issue_bound(&h, req.ident, &row, stored[:], allocator)
	}
	return {}, .Corrupt
}

// Issues a fresh generation, stages it, arms it in its own commit, links the
// final leaf once and records the outcome. The lock is held throughout.
@(private)
issue_bound :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	if fault("issue-before") {
		return {}, .Full
	}
	if cancel_requested() {
		return keep_with(h, ident, row, payload, .Cancelled, allocator)
	}
	if row.revision >= max(i64) - 4 {
		return {}, .Exhausted
	}
	if e := root_bound(h); e != .None {
		return {}, e
	}
	dir, derr := open_bound_sink(h, row.sink)
	if derr != .None {
		return {}, derr
	}
	defer ev_close(dir)
	stage_buf: [TOKEN_LEN + 8]u8
	stage := stage_name(&stage_buf, string(row.token[:]))
	// Recheck absence and a clean staging namespace before a fresh generation.
	if probe_leaf(dir, string(row.token[:])) != .Absent || probe_leaf(dir, stage) != .Absent {
		return {}, .Unsafe_Store
	}
	generation, found, gerr := sql_int(h.db, "SELECT next_generation FROM meta WHERE singleton=1", nil)
	if gerr != .None || !found || generation < 1 || generation == max(i64) {
		return {}, .Corrupt if gerr == .None else gerr
	}
	if e := begin(h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	if e := sql_write(h.db, "UPDATE meta SET next_generation=?1 WHERE singleton=1 AND next_generation=?2", []Arg{generation + 1, generation}, 1); e != .None {
		return {}, e
	}
	if e := sql_write(
		h.db,
		"INSERT INTO attempts(generation,row_id,owner,armed,outcome,closed,fault) VALUES(?1,?2,?3,0,0,0,0)",
		[]Arg{generation, row.row_id, h.owner[:]},
		1,
	); e != .None {
		return {}, e
	}
	if e := sql_write(
		h.db,
		"UPDATE events SET phase=1, generation=?1, revision=?2 WHERE row_id=?3 AND phase=0 AND revision=?4 AND generation=?5 AND waiting=0 AND quarantined=0",
		[]Arg{generation, next, row.row_id, row.revision, row.generation},
		1,
	); e != .None {
		return {}, e
	}
	if fault("issue-write") {
		return {}, .Full
	}
	if e := commit(h, "commit-issue"); e != .None {
		finished = true
		if !commit_ended(h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.phase != .Issued || check.generation != generation || check.revision != next {
			return {}, e
		}
	}
	finished = true
	row.phase = .Issued
	row.generation = generation
	row.revision = next
	_ = fault("issue-committed")

	frame: [policy.FRAME_MAX]u8
	n, framed := bound_frame(h, ident, row, payload, frame[:])
	if !framed {
		return settle_uncertain(h, ident, row, payload, .Corrupt, allocator)
	}
	fd, made := create_leaf(dir, stage)
	if !made {
		return settle_uncertain(h, ident, row, payload, .Storage, allocator)
	}
	staged := write_all(fd, frame[:n]) && sync_fd(fd)
	ev_close(fd)
	if !staged || fault("stage-written") {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Full, allocator)
	}
	if cancel_requested() {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Cancelled, allocator)
	}

	// Arm in a separate checked commit. Nothing links before it is durable.
	if aerr := arm_commit(h, ident, row); aerr != .None {
		if transaction_open(h) {
			// The arm is certainly not durable and nothing was linked.
			remove_stage(dir, stage)
			return {}, aerr
		}
		armed, known := attempt_armed(h, row)
		if !known || armed {
			// The outcome is unreadable or armed. Stop without further effects.
			return keep_with(h, ident, row, payload, .Uncertain, allocator)
		}
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, aerr, allocator)
	}
	_ = fault("arm-committed")

	if fault("link-before") {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Full, allocator)
	}
	if cancel_requested() {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Cancelled, allocator)
	}
	if !sink_still_pinned(h, row.sink, dir) {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Unsafe_Store, allocator)
	}
	stage_leaf, final_leaf: Leaf
	if ev_linkat(dir, leaf_of(&stage_leaf, stage), dir, leaf_of(&final_leaf, string(row.token[:])), 0) != 0 {
		remove_stage(dir, stage)
		return settle_uncertain(h, ident, row, payload, .Storage, allocator)
	}
	_ = fault("publish-linked")
	remove_stage(dir, stage)
	if !sync_fd(dir) {
		return settle_uncertain(h, ident, row, payload, .Storage, allocator)
	}
	_ = fault("publish-synced")

	if merr := mark_published(h, ident, row); merr != .None {
		return settle_uncertain(h, ident, row, payload, merr, allocator)
	}
	_ = fault("mark-committed")
	if e := fill(h, &snap, ident, row, payload, false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

// Durably arms the issued generation. After this commit a crash can never be
// proved to have left no final leaf.
@(private)
arm_commit :: proc(h: ^Handle, ident: Ident, row: ^Row) -> Error {
	if fault("arm-before") {
		return .Full
	}
	if row.revision == max(i64) {
		return .Exhausted
	}
	if e := begin(h); e != .None {
		return e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	if e := sql_write(
		h.db,
		"UPDATE attempts SET armed=1 WHERE generation=?1 AND row_id=?2 AND armed=0 AND outcome=0 AND closed=0",
		[]Arg{row.generation, row.row_id},
		1,
	); e != .None {
		return e
	}
	if e := sql_write(
		h.db,
		"UPDATE events SET revision=?1 WHERE row_id=?2 AND phase=1 AND generation=?3 AND revision=?4",
		[]Arg{next, row.row_id, row.generation, row.revision},
		1,
	); e != .None {
		return e
	}
	if fault("arm-write") {
		return .Full
	}
	if e := commit(h, "commit-arm"); e != .None {
		finished = true
		if !commit_ended(h) {
			return e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.revision != next {
			return e
		}
	}
	finished = true
	row.revision = next
	return .None
}

// Marks the synced publication. The attempt and the event change together.
@(private)
mark_published :: proc(h: ^Handle, ident: Ident, row: ^Row) -> Error {
	if fault("mark-before") {
		return .Full
	}
	if row.revision == max(i64) {
		return .Exhausted
	}
	if e := begin(h); e != .None {
		return e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	if e := sql_write(
		h.db,
		"UPDATE attempts SET outcome=1, closed=1 WHERE generation=?1 AND row_id=?2 AND armed=1 AND outcome=0",
		[]Arg{row.generation, row.row_id},
		1,
	); e != .None {
		return e
	}
	if e := sql_write(
		h.db,
		"UPDATE events SET published=1, revision=?1 WHERE row_id=?2 AND phase=1 AND published=0 AND generation=?3 AND revision=?4",
		[]Arg{next, row.row_id, row.generation, row.revision},
		1,
	); e != .None {
		return e
	}
	if e := commit(h, "commit-mark"); e != .None {
		finished = true
		if !commit_ended(h) {
			return e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || !check.published || check.revision != next {
			return e
		}
	}
	finished = true
	row.published = true
	row.revision = next
	return .None
}

// Acknowledges one published or uncertain event on exact durable evidence.
// Requires the current revision and sink. Only ack inserts a receipt.
ack_bound :: proc(root: string, req: Bound_Request, allocator := context.allocator) -> (snap: Snapshot, err: Error) {
	if !bound_request_ok(req) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.format != .Bound_V2 {
		return {}, .Unsupported
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_row(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req.auth)
	if authorized {
		if e := retire_journal(&h); e != .None {
			return {}, e
		}
	}
	if gerr := gate_error(&row, req.sink, req.revision, authorized, why, row.phase == .Confirmed); gerr != .None {
		if !authorized {
			return {}, gerr
		}
		return keep_with(&h, req.ident, &row, stored[:], gerr, allocator)
	}
	cursor, cerr := source_cursor(&h, req.source)
	if cerr != .None {
		return {}, cerr
	}
	evidence: policy.Evidence = .Missing
	if row.phase == .Issued || row.phase == .Uncertain {
		dir, derr := open_bound_sink(&h, row.sink)
		if derr != .None {
			return {}, derr
		}
		frame: [policy.FRAME_MAX]u8
		n, framed := bound_frame(&h, req.ident, &row, stored[:], frame[:])
		if !framed {
			ev_close(dir)
			return {}, .Corrupt
		}
		seen := inspect_sink(dir, string(row.token[:]), frame[:n], true)
		ev_close(dir)
		armed, known := attempt_armed(&h, &row)
		// A final leaf without a durable arm is an inconsistent history.
		if seen.known && known && armed {
			evidence = seen.evidence
		}
		_ = fault("ack-verified")
	}
	verdict := policy.ack_decide(
		policy.Ack_Facts {
			phase = row.phase,
			authorized = authorized,
			evidence = evidence,
			cursor = cursor,
			position = row.position,
			cancelled = cancel_requested(),
		},
	)
	switch verdict {
	case .Refuse:
		return {}, why
	case .Not_Pending:
		return keep_with(&h, req.ident, &row, stored[:], .Not_Pending, allocator)
	case .Missing:
		return keep_with(&h, req.ident, &row, stored[:], .Evidence_Missing, allocator)
	case .Mismatch:
		return keep_with(&h, req.ident, &row, stored[:], .Evidence_Mismatch, allocator)
	case .Cancel:
		return keep_with(&h, req.ident, &row, stored[:], .Cancelled, allocator)
	case .Conflict:
		return {}, .Conflict
	case .Already:
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		return snap, .None
	case .Confirm:
		return confirm_bound(&h, req.ident, &row, cursor, stored[:], allocator)
	}
	return {}, .Corrupt
}

// One transaction inserts the receipt, closes the attempt, confirms the event,
// advances the cursor and promotes the waiting successor.
@(private)
confirm_bound :: proc(h: ^Handle, ident: Ident, row: ^Row, cursor: i64, payload: []u8, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	next_cur, advanced := policy.next_cursor(cursor, row.position)
	if !advanced {
		return {}, .Conflict
	}
	if row.revision == max(i64) {
		return {}, .Exhausted
	}
	if e := root_bound(h); e != .None {
		return {}, e
	}
	has_waiter, werr := count_where(h, "SELECT count(*) FROM events WHERE source=?1 AND waiting=1", []Arg{ident.source})
	if werr != .None {
		return {}, werr
	}
	if has_waiter && row.position == max(i64) {
		return {}, .Corrupt
	}
	if e := begin(h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	if e := sql_write(h.db, "INSERT INTO receipts(row_id,generation,sink) VALUES(?1,?2,?3)", []Arg{row.row_id, row.generation, policy.sink_name(row.sink)}, 1); e != .None {
		return {}, e
	}
	if e := sql_write(
		h.db,
		"UPDATE attempts SET outcome=1, closed=1 WHERE generation=?1 AND row_id=?2 AND armed=1",
		[]Arg{row.generation, row.row_id},
		1,
	); e != .None {
		return {}, e
	}
	if e := sql_write(
		h.db,
		"UPDATE events SET phase=3, published=1, revision=?1 WHERE row_id=?2 AND phase IN (1,2) AND quarantined=0 AND generation=?3 AND revision=?4",
		[]Arg{next, row.row_id, row.generation, row.revision},
		1,
	); e != .None {
		return {}, e
	}
	if e := sql_write(h.db, "UPDATE sources SET cursor=?1 WHERE source=?2 AND cursor=?3", []Arg{next_cur, ident.source, cursor}, 1); e != .None {
		return {}, e
	}
	if has_waiter {
		if e := sql_write(
			h.db,
			"UPDATE events SET waiting=0, revision=revision+1 WHERE source=?1 AND waiting=1 AND phase=0 AND position=?2 AND revision<9223372036854775807",
			[]Arg{ident.source, row.position + 1},
			1,
		); e != .None {
			return {}, e
		}
	}
	if fault("ack-write") {
		return {}, .Full
	}
	if e := commit(h, "commit-ack"); e != .None {
		finished = true
		if !commit_ended(h) {
			return {}, e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.phase != .Confirmed {
			return {}, e
		}
	}
	finished = true
	_ = fault("ack-committed")
	again: Row
	if e := load_bound_row(h, ident.source, ident.event, &again, payload); e != .None || !again.found || again.phase != .Confirmed || !again.has_receipt {
		return {}, .Corrupt
	}
	if e := fill(h, &snap, ident, &again, payload, false, allocator); e != .None {
		return {}, e
	}
	return snap, .None
}

// Reads the sink and the attempt history of an uncertain head without any
// repair and fills the evidence facts. Anything that cannot be established
// leaves known false.
@(private)
collect_evidence :: proc(h: ^Handle, ident: Ident, row: ^Row, payload: []u8, facts: ^policy.Reconcile_Facts) {
	facts.known = false
	hist, herr := load_history(h, row.row_id)
	if herr != .None {
		return
	}
	if root_bound(h) != .None {
		return
	}
	dir, derr := open_bound_sink(h, row.sink)
	if derr != .None {
		return
	}
	defer ev_close(dir)
	frame: [policy.FRAME_MAX]u8
	n, framed := bound_frame(h, ident, row, payload, frame[:])
	if !framed {
		return
	}
	seen := inspect_sink(dir, string(row.token[:]), frame[:n], false)
	if root_bound(h) != .None || !sink_still_pinned(h, row.sink, dir) {
		return
	}
	facts.evidence = seen.evidence
	facts.known = seen.known && !seen.stage
	facts.zero_effects = policy.zero_effects(
		policy.History_Facts {
			attempts = hist.attempts,
			armed = hist.armed,
			published = hist.published,
			open = hist.open,
			receipt = row.has_receipt,
			stage = seen.stage,
			consistent = hist.attempts > 0 && hist.latest == row.generation,
			custody = h.mode == .Write,
		},
	)
}

@(private)
note_decision :: proc(snap: ^Snapshot, req: Reconcile_Request, evidence: policy.Evidence, result_revision: i64) {
	snap.reconciled = true
	snap.action = req.action
	snap.evidence = evidence
	snap.input_revision = req.revision
	snap.result_revision = result_revision
}

// Reconciles one uncertain head of a bound store. Nothing is sent, confirmed
// or advanced. A committed decision either returns the head to pending, with
// no effect possible, or seals it as a dead letter.
@(private)
reconcile_bound :: proc(root: string, req: Reconcile_Request, allocator: runtime.Allocator) -> (snap: Snapshot, err: Error) {
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.format != .Bound_V2 {
		return {}, .Unsupported
	}
	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_row(&h, req.source, req.event, &row, stored[:]); e != .None {
		return {}, e
	}
	if !row.found {
		return {}, .Unknown_Event
	}
	if !row.binding_ok {
		return {}, .Corrupt
	}
	authorized, why := check_authority(&row, req.auth)
	if !authorized {
		return {}, why
	}
	// A stored decision is checked before any stale revision is rejected.
	rec: [3]i64
	seen, rerr := sql_ints(h.db, "SELECT action, evidence, result_revision FROM reconciliations WHERE row_id=?1 AND input_revision=?2", []Arg{row.row_id, req.revision}, rec[:])
	if rerr != .None {
		return {}, rerr
	}
	if seen {
		if Reconcile_Action(rec[0]) != req.action || req.sink != policy.sink_name(row.sink) {
			return {}, .Conflict
		}
		if e := fill(&h, &snap, req.ident, &row, stored[:], true, allocator); e != .None {
			return {}, e
		}
		note_decision(&snap, req, policy.Evidence(rec[1]), rec[2])
		return snap, .None
	}

	facts := policy.Reconcile_Facts {
		format      = .Bound_V2,
		phase       = row.phase,
		authorized  = authorized,
		revision_ok = req.revision == row.revision,
		sink_ok     = req.sink == policy.sink_name(row.sink),
		quarantined = row.quarantined,
		cancelled   = cancel_requested(),
	}
	if facts.revision_ok && facts.sink_ok && row.phase == .Uncertain && !row.quarantined && !facts.cancelled {
		collect_evidence(&h, req.ident, &row, stored[:], &facts)
	}
	verdict := policy.reconcile_decide(req.action, facts)
	switch verdict {
	case .Refuse:
		return {}, why
	case .Unsupported:
		return {}, .Unsupported
	case .Stale:
		return keep_with(&h, req.ident, &row, stored[:], .Stale_Revision, allocator)
	case .Wrong_Sink:
		return keep_with(&h, req.ident, &row, stored[:], .Wrong_Sink, allocator)
	case .Not_Uncertain:
		not_head: Error = .Not_Pending
		if row.quarantined {
			not_head = .Quarantined
		}
		return keep_with(&h, req.ident, &row, stored[:], not_head, allocator)
	case .Cancel:
		return keep_with(&h, req.ident, &row, stored[:], .Cancelled, allocator)
	case .Remain_Uncertain:
		return keep_with(&h, req.ident, &row, stored[:], .Uncertain, allocator)
	case .Grant_Retry, .Seal_Quarantine:
	}
	if e := commit_reconciliation(&h, req.ident, &row, req, verdict == .Grant_Retry, facts.evidence); e != .None {
		return {}, e
	}
	_ = fault("reconcile-committed")
	again: Row
	if e := load_bound_row(&h, req.source, req.event, &again, stored[:]); e != .None || !again.found || again.revision != row.revision {
		return {}, .Corrupt
	}
	if e := fill(&h, &snap, req.ident, &again, stored[:], false, allocator); e != .None {
		return {}, e
	}
	note_decision(&snap, req, facts.evidence, again.revision)
	return snap, .None
}

// One transaction changes the event and records the decision. The expected
// row, phase, generation and revision must still match.
@(private)
commit_reconciliation :: proc(h: ^Handle, ident: Ident, row: ^Row, req: Reconcile_Request, retry: bool, evidence: policy.Evidence) -> Error {
	if row.revision == max(i64) {
		return .Exhausted
	}
	if e := root_bound(h); e != .None {
		return e
	}
	if e := begin(h); e != .None {
		return e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	next := row.revision + 1
	update: cstring = "UPDATE events SET quarantined=1, revision=?1 WHERE row_id=?2 AND phase=2 AND quarantined=0 AND revision=?3 AND generation=?4"
	if retry {
		update = "UPDATE events SET phase=0, published=0, revision=?1 WHERE row_id=?2 AND phase=2 AND quarantined=0 AND revision=?3 AND generation=?4"
	}
	if e := sql_write(h.db, update, []Arg{next, row.row_id, row.revision, row.generation}, 1); e != .None {
		return e
	}
	record := []Arg{row.row_id, req.revision, i64(req.action), policy.sink_name(row.sink), string(row.token[:]), row.position, i64(evidence), next}
	if e := sql_write(
		h.db,
		"INSERT INTO reconciliations(row_id,input_revision,action,sink,token,position,evidence,result_revision) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
		record,
		1,
	); e != .None {
		return e
	}
	if fault("reconcile-write") {
		return .Full
	}
	if e := commit(h, "commit-reconcile"); e != .None {
		finished = true
		if !commit_ended(h) {
			return e
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_bound_row(h, ident.source, ident.event, &check, scratch[:]) != .None || !check.found || check.revision != next {
			return e
		}
		action: [1]i64
		seen, rerr := sql_ints(h.db, "SELECT action FROM reconciliations WHERE row_id=?1 AND input_revision=?2", []Arg{row.row_id, req.revision}, action[:])
		if rerr != .None || !seen {
			return e
		}
	}
	finished = true
	row.revision = next
	return .None
}
