#+build darwin
package eventstore

// One foreground R5 occurrence call. The caller supplies the fixed observation,
// the already authorized instance, routine and cursor, and the overlap counts.
// Pure evaluation lives in odin/occurrence. This file turns its verdict into
// one checked ledger effect under the same exclusive lock, transaction, token
// and fixed sink binding as ordinary receive. It never reads a clock, starts a
// workflow, publishes or acknowledges anything.
//
// A source `routine.<id>` is bound to its routine in the same transaction as
// its first pending event. Ordinary receive refuses bound sources and this
// operation refuses unbound existing sources.

import "../occurrence"
import policy "./policy"

Occurrence_Request :: struct {
	instance: string,
	routine:  string,
	observed: string,
	zone:     string,
	cron:     string, // exactly one of cron and every
	every:    string,
	position: i64,
	binding:  occurrence.Layer,
	workflow: occurrence.Layer,
	counts:   occurrence.Counts,
	accept:   bool,
}

Occurrence_Verdict :: enum u8 {
	No_Match,
	Stale,
	Skipped,
	New, // preview of a fresh event, or the event that was just accepted
	Duplicate,
}

Occurrence_Result :: struct {
	verdict:    Occurrence_Verdict,
	evaluated:  bool,
	accepted:   bool,
	evaluation: occurrence.Evaluation,
	source_buf: [occurrence.SOURCE_MAX]u8,
	source_len: int,
	event_buf:  [occurrence.KEY_LEN]u8,
	event_len:  int,
	snapshot:   Snapshot,
}

// Borrowed from the result. Valid while the result is not moved or copied.
occurrence_source :: proc(r: ^Occurrence_Result) -> string {
	return string(r.source_buf[:r.source_len])
}

occurrence_event :: proc(r: ^Occurrence_Result) -> string {
	return string(r.event_buf[:r.event_len])
}

@(private)
source_binding :: proc(h: ^Handle, source: string) -> (bound: bool, table: bool, err: Error) {
	n, _, e := sql_int(h.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='source_bindings'", nil)
	if e != .None {
		return false, false, e
	}
	if n == 0 {
		return false, false, .None
	}
	c, _, e2 := sql_int(h.db, "SELECT count(*) FROM source_bindings WHERE source=?1", []Arg{source})
	return c > 0, true, e2
}

@(private)
map_pure_error :: proc(e: occurrence.Error) -> Error {
	#partial switch e {
	case .None:
		return .None
	case .Zone_Unavailable:
		return .Unsupported
	case .Work_Exhausted, .No_Progress:
		return .Exhausted
	}
	return .Invalid_Input
}

// Inspects, or with accept commits, the latest due occurrence of one routine.
// Without accept the store is opened read only and nothing is written.
occurrence_run :: proc(root: string, req: Occurrence_Request, allocator := context.allocator) -> (res: Occurrence_Result, err: Error) {
	if !policy.valid_id(req.instance) || !occurrence.valid_routine(req.routine) || req.position <= 0 {
		return {}, .Invalid_Input
	}
	if (req.cron == "") == (req.every == "") || len(req.cron) > occurrence.EXPR_MAX || len(req.every) > occurrence.EXPR_MAX {
		return {}, .Invalid_Input
	}
	expr_buf: [64]u8
	expr := req.cron
	if req.every != "" {
		e, eerr := occurrence.expression_every(req.every, expr_buf[:])
		if eerr != .None {
			return {}, .Invalid_Input
		}
		expr = e
	}
	obs, ierr := occurrence.parse_instant(req.observed)
	if ierr != .None {
		return {}, .Invalid_Input
	}
	zone: Zone_Handle
	if e := zone_open(req.zone, &zone); e != .None {
		return {}, e
	}
	defer zone_close(&zone)
	ev, perr := occurrence.evaluate(
		occurrence.Input {
			routine = req.routine,
			zone_id = req.zone,
			expr = expr,
			observed = obs,
			zone = zone_of(&zone),
			binding = req.binding,
			workflow = req.workflow,
			counts = req.counts,
		},
	)
	if perr != .None {
		return {}, map_pure_error(perr)
	}
	res.evaluation = ev
	res.evaluated = true
	source, _ := occurrence.source_name(req.routine, res.source_buf[:])
	res.source_len = len(source)
	eligible := ev.outcome == .Eligible
	if eligible {
		key, _ := occurrence.event_key(ev.selected, res.event_buf[:])
		res.event_len = len(key)
	}
	payload_buf: [occurrence.PAYLOAD_LIMIT]u8
	payload_len := 0
	if eligible {
		n, ok := occurrence.payload_encode(
			payload_buf[:],
			occurrence.Payload_Fields {
				routine = req.routine,
				zone_id = req.zone,
				schedule = ev.schedule,
				selected = ev.selected,
				resolved = ev.resolved,
				counts = req.counts,
				decision = ev.decision,
				projected = ev.projected,
			},
		)
		if !ok {
			return res, .Invalid_Input
		}
		payload_len = n
	}
	payload := payload_buf[:payload_len]
	write := req.accept && eligible && occurrence.admits_event(ev.decision)

	h: Handle
	if e := open_handle(&h, root, req.instance, .Write if write else .Read); e != .None {
		return res, e
	}
	defer close_handle(&h)
	if !eligible {
		res.verdict = .No_Match if ev.outcome == .No_Match else .Stale
		return res, .None
	}
	if write {
		if e := begin(&h); e != .None {
			return res, e
		}
	} else if e := sql_execute(h.db, "BEGIN"); e != .None {
		return res, e
	}
	finished := false
	defer if !finished {
		rollback(&h)
	}

	ident := Ident {
		instance = req.instance,
		source   = source,
		event    = occurrence_event(&res),
	}
	bound, table, berr := source_binding(&h, source)
	if berr != .None {
		return res, berr
	}
	has_source, serr := count_where(&h, "SELECT count(*) FROM sources WHERE source=?1", []Arg{source})
	if serr != .None {
		return res, serr
	}
	// An existing source without a binding belongs to ordinary receive.
	other_source := has_source && !bound
	if bound {
		same, merr := count_where(&h, "SELECT count(*) FROM source_bindings WHERE source=?1 AND routine=?2", []Arg{source, req.routine})
		if merr != .None {
			return res, merr
		}
		if !same || !has_source {
			return res, .Corrupt
		}
	}

	row: Row
	stored: [PAYLOAD_MAX]u8
	if e := load_row(&h, source, ident.event, &row, stored[:]); e != .None {
		return res, e
	}
	facts := occurrence.Ledger_Facts {
		foreign_source = other_source,
		key_found      = row.found,
		key_same       = row.found && row.position == req.position && row.binding_ok && string(stored[:row.payload_len]) == string(payload),
	}
	if has_source && !other_source {
		c, cerr := source_cursor(&h, source)
		if cerr != .None {
			return res, cerr
		}
		facts.cursor = c
		last_secs, have_last, lerr := last_accepted_second(&h, source)
		if lerr != .None {
			return res, lerr
		}
		facts.has_last, facts.last = have_last, last_secs
	}
	if !row.found && !other_source {
		held, herr := count_where(&h, "SELECT count(*) FROM events WHERE source=?1 AND position=?2", []Arg{source, req.position})
		if herr != .None {
			return res, herr
		}
		open_rows, oerr := count_where(&h, "SELECT count(*) FROM events WHERE source=?1 AND phase<3", []Arg{source})
		if oerr != .None {
			return res, oerr
		}
		facts.position_held, facts.unsettled = held, open_rows
	}
	switch occurrence.ledger_decide(req.position, ev.decision, ev.selected, facts) {
	case .Invalid:
		return res, .Invalid_Input
	case .Conflict:
		return res, .Conflict
	case .Overlap:
		return res, .Overlap
	case .Gap:
		return res, .Gap
	case .Exhausted:
		return res, .Exhausted
	case .Rollback:
		return res, .Rollback
	case .Full:
		return res, .Full
	case .Skipped:
		res.verdict = .Skipped
		return res, .None
	case .Duplicate:
		if e := fill(&h, &res.snapshot, ident, &row, stored[:], true, allocator); e != .None {
			return res, e
		}
		res.verdict = .Duplicate
		return res, .None
	case .Accept:
	}
	if !write {
		res.verdict = .New
		return res, .None
	}

	// Commit path. Recheck cancellation and the pinned root before effects.
	if fault("occurrence-write") {
		return res, .Full
	}
	if cancel_requested() {
		return res, .Cancelled
	}
	if e := root_bound(&h); e != .None {
		return res, e
	}
	next, found, nerr := sql_int(h.db, "SELECT next_row FROM meta WHERE singleton=1", nil)
	if nerr != .None || !found || next < 1 || next == max(i64) {
		return res, .Corrupt if nerr == .None else nerr
	}
	if !table {
		if e := sql_execute(h.db, BINDING_SCHEMA); e != .None {
			return res, e
		}
	}
	if e := sql_write(h.db, "UPDATE meta SET next_row=?1 WHERE singleton=1 AND next_row=?2", []Arg{next + 1, next}, 1); e != .None {
		return res, e
	}
	if !has_source {
		if e := sql_write(h.db, "INSERT INTO sources(source,cursor) VALUES(?1,0)", []Arg{source}, 1); e != .None {
			return res, e
		}
		if e := sql_write(h.db, "INSERT INTO source_bindings(source,routine) VALUES(?1,?2)", []Arg{source, req.routine}, 1); e != .None {
			return res, e
		}
	}
	_ = fault("occurrence-binding")
	token := derive_token(h.authority, next, ident, req.position)
	insert := []Arg{next, source, ident.event, req.position, payload, SINK_BINDING, string(token[:])}
	if e := sql_write(
		h.db,
		"INSERT INTO events(row_id,source,event_id,position,payload,binding,token,phase,published,generation) VALUES(?1,?2,?3,?4,?5,?6,?7,0,0,0)",
		insert,
		1,
	); e != .None {
		return res, e
	}
	if fault("occurrence-commit") {
		return res, .Full
	}
	if e := commit(&h, "commit-occurrence"); e != .None {
		// An ambiguous outcome is inspected before anything is reported.
		finished = true
		if !commit_ended(&h) {
			return res, .Uncertain
		}
		check: Row
		scratch: [PAYLOAD_MAX]u8
		if load_row(&h, source, ident.event, &check, scratch[:]) != .None || !check.found || check.position != req.position || string(scratch[:check.payload_len]) != string(payload) {
			return res, .Uncertain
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
			payload_len = len(payload),
		}
		copy(stored[:], payload)
	}
	_ = fault("occurrence-committed")
	if e := fill(&h, &res.snapshot, ident, &row, stored[:], false, allocator); e != .None {
		return res, e
	}
	res.verdict = .New
	res.accepted = true
	return res, .None
}

// The second of the newest accepted row of a bound source.
@(private)
last_accepted_second :: proc(h: ^Handle, source: string) -> (secs: i64, found: bool, err: Error) {
	stmt, perr := sql_prepare(h.db, "SELECT event_id FROM events WHERE source=?1 ORDER BY position DESC LIMIT 1")
	if perr != .None {
		return 0, false, perr
	}
	defer _ = sql_finish(stmt)
	if e := sql_bind_all(stmt, []Arg{source}); e != .None {
		return 0, false, e
	}
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return 0, false, .None
	}
	if rc != SQLITE_ROW {
		return 0, false, sql_error(rc)
	}
	key: [occurrence.KEY_LEN + 1]u8
	n, ok := column_text(stmt, 0, key[:])
	if !ok {
		return 0, false, .Corrupt
	}
	parsed, pok := occurrence.parse_event_key(string(key[:n]))
	if !pok {
		return 0, false, .Corrupt
	}
	return parsed, true, .None
}

// Releases the owned snapshot of a result.
occurrence_result_destroy :: proc(r: ^Occurrence_Result) {
	snapshot_destroy(&r.snapshot)
}
