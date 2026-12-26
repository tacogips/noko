#+build darwin
package eventstore

// Hook admission over the R5 ledger. One admit takes the exclusive store lock,
// reloads every fact inside one SQLite transaction, calls the caller supplied
// pure decision procedure once, validates the returned mutation against the
// store's own constraints and applies it or rolls everything back. The store
// never imports the hook packages and never decides admission itself. It only
// refuses what its schema, quotas and source binding cannot hold.
//
// Hook tables exist only after an authorized writable hook open creates them.
// A read never migrates, repairs or writes.

import "base:intrinsics"
import policy "./policy"

@(private)
hex_of :: proc(out: []u8, digest: [HOOK_DIGEST_LEN]u8) {
	digits := "0123456789abcdef"
	d := digest
	for i in 0 ..< HOOK_DIGEST_LEN {
		out[2 * i] = digits[d[i] >> 4]
		out[2 * i + 1] = digits[d[i] & 15]
	}
}

@(private)
hook_key_valid :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > HOOK_KEY_MAX {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !alnum && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

// Static checks of one request before any file is opened.
@(private)
hook_request_valid :: proc(req: ^Hook_Request) -> bool {
	if !policy.valid_id(req.instance) || !policy.valid_id(req.source) || !policy.valid_id(req.scope) || !policy.valid_id(req.kind) {
		return false
	}
	if !hook_key_valid(req.replay_key) || len(req.relay_id) != HOOK_RELAY_LEN {
		return false
	}
	hex: [HOOK_RELAY_LEN]u8
	hex_of(hex[:], req.digest)
	if string(hex[:]) != req.relay_id || req.profile > HOOK_PROFILE_MAX {
		return false
	}
	if req.key_quota < 1 || req.key_quota > HOOK_QUOTA_MAX || req.outcome_quota < 1 || req.outcome_quota > HOOK_QUOTA_MAX {
		return false
	}
	if req.supported {
		return len(req.payload) >= 1 && len(req.payload) <= PAYLOAD_MAX
	}
	return len(req.payload) == 0
}

// Reads one stored identity row. The kind is copied into kind_buf.
@(private)
hook_row_load :: proc(h: ^Handle, sql: cstring, source, key: string, row: ^Hook_Row, kind_buf: []u8) -> Error {
	row^ = {}
	stmt, perr := sql_prepare(h.db, sql)
	if perr != .None {
		return perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{source, key}); e != .None {
		return e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	if rc != SQLITE_ROW {
		return sql_error(rc)
	}
	if !column_is_int(stmt, 0) || !column_is_int(stmt, 2) || !column_is_int(stmt, 4) {
		return .Corrupt
	}
	kn, kok := column_text(stmt, 1, kind_buf)
	dn, dok := column_blob(stmt, 3, row.digest[:])
	outcome := sqlite3_column_int64(stmt, 4)
	row.seq = sqlite3_column_int64(stmt, 0)
	row.time = sqlite3_column_int64(stmt, 2)
	if !kok || !dok || dn != HOOK_DIGEST_LEN || !policy.valid_id(string(kind_buf[:kn])) || row.seq < 1 || outcome < 0 || outcome > 1 {
		return .Corrupt
	}
	row.kind = string(kind_buf[:kn])
	row.dead = outcome == 1
	if column_is_int(stmt, 5) {
		row.position = sqlite3_column_int64(stmt, 5)
	} else if sqlite3_column_type(stmt, 5) != SQLITE_NULL_TYPE {
		return .Corrupt
	}
	if row.dead == (row.position != 0) || row.position < 0 {
		return .Corrupt
	}
	if sqlite3_step(stmt) != SQLITE_DONE {
		return .Corrupt
	}
	row.found = true
	return .None
}

// Source binding. A bound source must carry the same scope, profile and key
// fingerprint. A new source may not collide with another binding on scope and
// profile or on the key fingerprint, nor with an unrelated R5 source.
@(private)
hook_binding :: proc(h: ^Handle, req: ^Hook_Request) -> (Hook_Binding, Error) {
	stmt, perr := sql_prepare(h.db, "SELECT scope, profile, fingerprint FROM hook_sources WHERE source=?1")
	if perr != .None {
		return .Unbound, perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{req.source}); e != .None {
		return .Unbound, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		scope: [ID_MAX]u8
		print: [HOOK_DIGEST_LEN]u8
		sn, sok := column_text(stmt, 0, scope[:])
		fn, fok := column_blob(stmt, 2, print[:])
		if !sok || !fok || fn != HOOK_DIGEST_LEN || !column_is_int(stmt, 1) {
			return .Unbound, .Corrupt
		}
		profile := sqlite3_column_int64(stmt, 1)
		if sqlite3_step(stmt) != SQLITE_DONE {
			return .Unbound, .Corrupt
		}
		if string(scope[:sn]) != req.scope || profile != i64(req.profile) || print != req.fingerprint {
			return .Unbound, .Conflict
		}
		return .Bound, .None
	}
	if rc != SQLITE_DONE {
		return .Unbound, sql_error(rc)
	}
	print := req.fingerprint
	taken, terr := count_where(h, "SELECT count(*) FROM hook_sources WHERE (scope=?1 AND profile=?2) OR fingerprint=?3", []Arg{req.scope, i64(req.profile), print[:]})
	if terr != .None {
		return .Unbound, terr
	}
	related, rerr := count_where(h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{req.source})
	if rerr != .None {
		return .Unbound, rerr
	}
	if taken || related {
		return .Unbound, .Conflict
	}
	return .Unbound, .None
}

@(private)
hook_scalar :: proc(h: ^Handle, sql: cstring, args: []Arg) -> (i64, Error) {
	if e := read_halted(h.budget); e != .None {
		return 0, e
	}
	v, found, err := sql_int(h.db, sql, args)
	if err != .None {
		return 0, err
	}
	if !found {
		return 0, .Corrupt
	}
	return v, .None
}

// Reloads every fact under the writer lock. Quotas in the facts are the larger
// of the stored and the requested value. The stored values come back too, so
// an applied admit can raise them and never lower them.
@(private)
hook_load_facts :: proc(h: ^Handle, req: ^Hook_Request, f: ^Hook_Facts, replay_kind, relay_kind: []u8) -> (stored_keys, stored_outcomes: i64, err: Error) {
	f^ = {}
	e: Error
	f.binding, e = hook_binding(h, req)
	if e != .None {
		return 0, 0, e
	}
	if e = hook_row_load(h, HOOK_REPLAY_SQL, req.source, req.replay_key, &f.replay, replay_kind); e != .None {
		return 0, 0, e
	}
	if e = hook_row_load(h, HOOK_RELAY_SQL, req.source, req.relay_id, &f.relay, relay_kind); e != .None {
		return 0, 0, e
	}
	if f.keys, e = hook_scalar(h, "SELECT count(*) FROM hook_keys", nil); e != .None {
		return 0, 0, e
	}
	if f.outcomes, e = hook_scalar(h, "SELECT count(*) FROM hook_intake", nil); e != .None {
		return 0, 0, e
	}
	if stored_keys, e = hook_scalar(h, "SELECT key_quota FROM hook_state WHERE singleton=1", nil); e != .None {
		return 0, 0, e
	}
	if stored_outcomes, e = hook_scalar(h, "SELECT outcome_quota FROM hook_state WHERE singleton=1", nil); e != .None {
		return 0, 0, e
	}
	f.key_quota = max(stored_keys, req.key_quota)
	f.outcome_quota = max(stored_outcomes, req.outcome_quota)
	if e = read_halted(h.budget); e != .None {
		return 0, 0, e
	}
	if f.cursor, _, e = sql_int(h.db, "SELECT cursor FROM sources WHERE source=?1", []Arg{req.source}); e != .None {
		return 0, 0, e
	}
	top: i64
	if top, e = hook_scalar(h, "SELECT coalesce(max(position),0) FROM events WHERE source=?1", []Arg{req.source}); e != .None {
		return 0, 0, e
	}
	f.next_position = top if top == max(i64) else top + 1
	if e = read_halted(h.budget); e != .None {
		return 0, 0, e
	}
	if f.unsettled, e = count_where(h, "SELECT count(*) FROM events WHERE source=?1 AND phase<3", []Arg{req.source}); e != .None {
		return 0, 0, e
	}
	if f.intake_seq, e = hook_scalar(h, "SELECT coalesce(max(seq),0) FROM hook_intake", nil); e != .None {
		return 0, 0, e
	}
	f.cancelled = cancel_requested()
	return stored_keys, stored_outcomes, .None
}

// Compile-time seeded defect for a negative control. Empty in production.
@(private)
HOOK_MUTANT :: #config(EVENTSTORE_HOOK_MUTANT, "")

@(private)
HOOK_REPLAY_SQL :: "SELECT i.seq, i.kind, i.recorded, i.digest, i.outcome, e.position FROM hook_keys k JOIN hook_intake i ON i.seq=k.seq LEFT JOIN events e ON e.row_id=i.row_id WHERE k.source=?1 AND k.replay_key=?2"
@(private)
HOOK_RELAY_SQL :: "SELECT i.seq, i.kind, i.recorded, i.digest, i.outcome, e.position FROM hook_intake i LEFT JOIN events e ON e.row_id=i.row_id WHERE i.relay_id=?2" when HOOK_MUTANT == "relay_any_source" else "SELECT i.seq, i.kind, i.recorded, i.digest, i.outcome, e.position FROM hook_intake i LEFT JOIN events e ON e.row_id=i.row_id WHERE i.source=?1 AND i.relay_id=?2"

// The store's own constraints on a decision. A hostile procedure cannot make
// the store skip the checked next position, exceed a quota, touch an unrelated
// source, hold two unsettled rows, retain a dead body or reuse a replay key.
@(private)
hook_decision_ok :: proc(req: ^Hook_Request, f: ^Hook_Facts, d: Hook_Decision) -> bool {
	m := d.mutation
	if !d.apply {
		if m != (Hook_Mutation{}) {
			return false
		}
		switch d.resolve {
		case .None:
			return true
		case .Replay:
			return f.replay.found
		case .Relay:
			return f.relay.found
		}
		return false
	}
	if d.resolve != .None || f.replay.found {
		return false
	}
	if m.intake != .None {
		if m.key != .Original || f.relay.found || f.intake_seq == max(i64) || m.seq != f.intake_seq + 1 {
			return false
		}
		if f.outcomes >= f.outcome_quota || f.keys >= f.key_quota || m.bind_source != (f.binding == .Unbound) {
			return false
		}
		switch m.intake {
		case .None:
			return false
		case .Pending:
			return req.supported && !f.unsettled && f.cursor < max(i64) && m.position == f.cursor + 1 && m.position == f.next_position
		case .Dead:
			return !req.supported && m.position == 0
		}
		return false
	}
	return m.key == .Alias && f.relay.found && f.binding == .Bound && !m.bind_source && m.seq == 0 && m.position == 0 && f.keys < f.key_quota
}

@(private)
hook_resolved :: proc(row: Hook_Row, res: ^Hook_Result) {
	res.receipt = row.seq
	res.dead = row.dead
	res.position = row.position
}

// Inserts the pending head in the form of the store's version. A bound store
// takes the sink from the immutable source mapping, never from the request.
@(private)
hook_insert_event :: proc(h: ^Handle, req: ^Hook_Request, row_id, position: i64, token: string) -> Error {
	if h.format == .Legacy_V1 {
		return sql_write(
			h.db,
			"INSERT INTO events(row_id,source,event_id,position,payload,binding,token,phase,published,generation) VALUES(?1,?2,?3,?4,?5,?6,?7,0,0,0)",
			[]Arg{row_id, req.source, req.relay_id, position, req.payload, SINK_BINDING, token},
			1,
		)
	}
	bind, berr := load_binding(h, req.source)
	if berr != .None {
		return berr
	}
	if !bind.found {
		return .Unbound_Source
	}
	return sql_write(
		h.db,
		"INSERT INTO events(row_id,source,event_id,position,payload,sink,token,phase,published,generation,revision,waiting,quarantined,fault) VALUES(?1,?2,?3,?4,?5,?6,?7,0,0,0,1,0,0,0)",
		[]Arg{row_id, req.source, req.relay_id, position, req.payload, policy.sink_name(bind.sink), token},
		1,
	)
}

// Decides ownership before any migration or repair. A registered source must
// match its registration and a new one must be unused. A bound store also needs
// the configured mapping and its pinned sink, even for dead letters and repeats.
@(private)
hook_ownership :: proc(h: ^Handle, req: ^Hook_Request) -> Error {
	if h.format == .Bound_V2 {
		bind, berr := load_binding(h, req.source)
		if berr != .None {
			return berr
		}
		if !bind.found {
			return .Unbound_Source
		}
		dir, derr := open_bound_sink(h, bind.sink)
		if derr != .None {
			return derr
		}
		ev_close(dir)
	}
	if h.shape == .Hook {
		_, e := hook_binding(h, req)
		return e
	}
	used, uerr := count_where(h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{req.source})
	if uerr != .None {
		return uerr
	}
	return .Conflict if used else .None
}

// Writes one validated mutation inside the open transaction.
@(private)
hook_apply :: proc(h: ^Handle, req: ^Hook_Request, f: ^Hook_Facts, stored_keys, stored_outcomes: i64, m: Hook_Mutation) -> Error {
	if f.key_quota != stored_keys || f.outcome_quota != stored_outcomes {
		if e := sql_write(h.db, "UPDATE hook_state SET key_quota=?1, outcome_quota=?2 WHERE singleton=1", []Arg{f.key_quota, f.outcome_quota}, 1); e != .None {
			return e
		}
	}
	digest := req.digest
	if m.bind_source {
		print := req.fingerprint
		if e := sql_write(
			h.db,
			"INSERT INTO hook_sources(source,scope,profile,fingerprint) VALUES(?1,?2,?3,?4)",
			[]Arg{req.source, req.scope, i64(req.profile), print[:]},
			1,
		); e != .None {
			return e
		}
	}
	if m.intake == .None {
		return sql_write(h.db, "INSERT INTO hook_keys(source,replay_key,role,seq) VALUES(?1,?2,1,?3)", []Arg{req.source, req.replay_key, f.relay.seq}, 1)
	}
	if m.intake == .Pending {
		next, found, nerr := sql_int(h.db, "SELECT next_row FROM meta WHERE singleton=1", nil)
		if nerr != .None || !found || next < 1 || next == max(i64) {
			return .Corrupt if nerr == .None else nerr
		}
		if e := sql_write(h.db, "UPDATE meta SET next_row=?1 WHERE singleton=1 AND next_row=?2", []Arg{next + 1, next}, 1); e != .None {
			return e
		}
		has_source, serr := count_where(h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{req.source})
		if serr != .None {
			return serr
		}
		if !has_source {
			if e := sql_write(h.db, "INSERT INTO sources(source,cursor) VALUES(?1,0)", []Arg{req.source}, 1); e != .None {
				return e
			}
		}
		ident := Ident {
			instance = req.instance,
			source   = req.source,
			event    = req.relay_id,
		}
		token := derive_token(h.authority, next, ident, m.position)
		if e := hook_insert_event(h, req, next, m.position, string(token[:])); e != .None {
			return e
		}
		row := []Arg{m.seq, req.source, req.kind, digest[:], req.time, req.relay_id, next}
		if e := sql_write(
			h.db,
			"INSERT INTO hook_intake(seq,source,kind,outcome,digest,recorded,relay_id,row_id) VALUES(?1,?2,?3,0,?4,?5,?6,?7)",
			row,
			1,
		); e != .None {
			return e
		}
	} else {
		row := []Arg{m.seq, req.source, req.kind, digest[:], req.time, req.relay_id}
		if e := sql_write(
			h.db,
			"INSERT INTO hook_intake(seq,source,kind,outcome,digest,recorded,relay_id,row_id) VALUES(?1,?2,?3,1,?4,?5,?6,NULL)",
			row,
			1,
		); e != .None {
			return e
		}
		if e := sql_write(h.db, "INSERT INTO hook_dead(seq,reason,relay_id) VALUES(?1,?2,?3)", []Arg{m.seq, HOOK_DEAD_REASON, req.relay_id}, 1); e != .None {
			return e
		}
	}
	if e := sql_write(h.db, "INSERT INTO hook_keys(source,replay_key,role,seq) VALUES(?1,?2,0,?3)", []Arg{req.source, req.replay_key, m.seq}, 1); e != .None {
		return e
	}
	// The checkpoint moves with the intake row, in the same transaction.
	return sql_write(h.db, "UPDATE hook_state SET checkpoint=?1 WHERE singleton=1 AND checkpoint=?2", []Arg{m.seq, f.intake_seq}, 1)
}

// The uncommitted catalog must already pass the validator of its version.
@(private)
hook_validate_migrated :: proc(h: ^Handle) -> Error {
	scratch: [ID_MAX]u8
	auth: [16]u8
	shape: Shape
	err: Error
	if h.format == .Bound_V2 {
		if _, err = sql_validate_bound(h.db, scratch[:], &auth, h.budget); err == .None {
			shape, err = sql_hook_shape(h.db)
		}
	} else {
		_, shape, err = sql_validate(h.db, scratch[:], &auth, h.budget)
	}
	if err != .None {
		return err
	}
	return .None if shape == .Hook else .Corrupt
}

// Creates the five hook tables in one transaction on a store that has none.
@(private)
hook_migrate :: proc(h: ^Handle, key_quota, outcome_quota: i64) -> Error {
	if e := halted(h.budget); e != .None {
		return e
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
	for statement in HOOK_SCHEMA {
		if e := sql_execute(h.db, statement); e != .None {
			return e
		}
	}
	if e := sql_write(h.db, "INSERT INTO hook_state(singleton,checkpoint,key_quota,outcome_quota) VALUES(1,0,?1,?2)", []Arg{key_quota, outcome_quota}, 1); e != .None {
		return e
	}
	if e := hook_validate_migrated(h); e != .None {
		return e
	}
	if fault("hook-migrate") {
		return .Full
	}
	if e := halted(h.budget); e != .None {
		return e
	}
	if e := sql_execute(h.db, "COMMIT"); e != .None {
		return e
	}
	finished = true
	h.shape = .Hook
	return .None
}

// Reconstructs a missing or lagging checkpoint from the contiguous intake
// records that open validation already matched to their receipts. A checkpoint
// that is ahead never reaches here, because validation refuses it.
@(private)
hook_repair :: proc(h: ^Handle) -> (repaired: bool, err: Error) {
	stored, serr := hook_scalar(h, "SELECT checkpoint FROM hook_state WHERE singleton=1", nil)
	if serr != .None {
		return false, serr
	}
	count, cerr := hook_scalar(h, "SELECT count(*) FROM hook_intake", nil)
	if cerr != .None {
		return false, cerr
	}
	if stored == count {
		return false, .None
	}
	if stored > count {
		return false, .Corrupt
	}
	if e := halted(h.budget); e != .None {
		return false, e
	}
	if e := root_bound(h); e != .None {
		return false, e
	}
	if e := begin(h); e != .None {
		return false, e
	}
	finished := false
	defer if !finished {
		rollback(h)
	}
	if e := sql_write(h.db, "UPDATE hook_state SET checkpoint=?1 WHERE singleton=1 AND checkpoint=?2", []Arg{count, stored}, 1); e != .None {
		return false, e
	}
	if fault("hook-repair") {
		return false, .Full
	}
	if e := halted(h.budget); e != .None {
		return false, e
	}
	if e := sql_execute(h.db, "COMMIT"); e != .None {
		return false, e
	}
	finished = true
	return true, .None
}

// Admits one verified record. The caller supplies the pure decision procedure
// and an opaque context it owns. The store calls the procedure once, under the
// writer lock, with facts reloaded in the same transaction. Returns the stored
// outcome the caller reports. Cancellation is checked before the effects and
// again immediately before commit. After commit nothing else is written. The
// budget bounds lock retries, validation, migration and repair, and is checked
// before each effect. A committed outcome is reported even past the budget.
hook_admit :: proc(root: string, request: Hook_Request, decide: Hook_Decide, ctx: rawptr, budget := Budget{}) -> (res: Hook_Result, err: Error) {
	when EVENTSTORE_FAULTS {
		intrinsics.atomic_store(&expire_flag, 0)
	}
	req := request
	if decide == nil || !hook_request_valid(&req) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, req.instance, .Write, nil, budget); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if e := hook_ownership(&h, &req); e != .None {
		return {}, e
	}
	if h.shape == .Plain {
		if e := hook_migrate(&h, req.key_quota, req.outcome_quota); e != .None {
			return {}, e
		}
	}
	repaired, rerr := hook_repair(&h)
	if rerr != .None {
		return {}, rerr
	}
	if fault("hook-before") {
		return {}, .Full
	}
	if e := halted(budget); e != .None {
		return {}, e
	}
	if e := root_bound(&h); e != .None {
		return {}, e
	}
	if e := begin(&h); e != .None {
		return {}, e
	}
	finished := false
	defer if !finished {
		rollback(&h)
	}
	facts: Hook_Facts
	replay_kind, relay_kind: [ID_MAX]u8
	stored_keys, stored_outcomes, lerr := hook_load_facts(&h, &req, &facts, replay_kind[:], relay_kind[:])
	if lerr != .None {
		return {}, lerr
	}
	decision := decide(ctx, req, facts)
	if !hook_decision_ok(&req, &facts, decision) {
		return {}, .Bad_Mutation
	}
	res.code = decision.code
	res.repaired = repaired
	if !decision.apply {
		#partial switch decision.resolve {
		case .Replay:
			hook_resolved(facts.replay, &res)
		case .Relay:
			hook_resolved(facts.relay, &res)
		}
		return res, .None
	}
	if e := halted(budget); e != .None {
		return {}, e
	}
	m := decision.mutation
	if e := hook_apply(&h, &req, &facts, stored_keys, stored_outcomes, m); e != .None {
		return {}, e
	}
	if fault("hook-write") {
		return {}, .Full
	}
	if e := halted(budget); e != .None {
		return {}, e
	}
	if e := commit(&h, "commit-hook"); e != .None {
		// An ambiguous outcome is inspected before anything is reported.
		finished = true
		if !commit_ended(&h) {
			return {}, e
		}
		want := m.seq if m.intake != .None else facts.relay.seq
		seen, found, ierr := sql_int(h.db, "SELECT seq FROM hook_keys WHERE source=?1 AND replay_key=?2", []Arg{req.source, req.replay_key})
		if ierr != .None || !found || seen != want {
			return {}, e
		}
	}
	finished = true
	_ = fault("hook-committed")
	res.applied = true
	if m.intake == .None {
		hook_resolved(facts.relay, &res)
	} else {
		res.receipt = m.seq
		res.dead = m.intake == .Dead
		res.position = m.position
	}
	return res, .None
}

// Read only summary of the hook ledger. Opens read only, validates every R5 and
// hook invariant except checkpoint equality and never writes or repairs. A
// checkpoint behind the stored evidence is reported as stale.
hook_inspect :: proc(root, instance: string) -> (sum: Hook_Summary, err: Error) {
	if !policy.valid_id(instance) {
		return {}, .Invalid_Input
	}
	h: Handle
	if e := open_handle(&h, root, instance, .Read); e != .None {
		return {}, e
	}
	defer close_handle(&h)
	if h.shape == .Plain {
		return {}, .None
	}
	e: Error
	if sum.intake, e = hook_scalar(&h, "SELECT count(*) FROM hook_intake", nil); e != .None {
		return {}, e
	}
	if sum.keys, e = hook_scalar(&h, "SELECT count(*) FROM hook_keys", nil); e != .None {
		return {}, e
	}
	if sum.checkpoint, e = hook_scalar(&h, "SELECT checkpoint FROM hook_state WHERE singleton=1", nil); e != .None {
		return {}, e
	}
	if sum.key_quota, e = hook_scalar(&h, "SELECT key_quota FROM hook_state WHERE singleton=1", nil); e != .None {
		return {}, e
	}
	if sum.outcome_quota, e = hook_scalar(&h, "SELECT outcome_quota FROM hook_state WHERE singleton=1", nil); e != .None {
		return {}, e
	}
	sum.present = true
	sum.stale = sum.checkpoint < sum.intake
	return sum, .None
}
