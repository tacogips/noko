package main

// ITF replay runner for tests/session_maintenance/session_maintenance.qnt.
// Every step drives the public sessionmaintenance decisions from the decoded
// inputs alone. Expected state is read only in compare.
//
// -define:MAINT_MUTANT=stale accepts a stale revision, =marker bypasses a
// foreign marker and =sqlite_fence skips the database row fence. The replay
// must reject a trace under each.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sm "../../../odin/sessionmaintenance"

MUTANT :: #config(MAINT_MUTANT, "")

STATE_VARS := [?]string{"inp", "fams", "holder", "reason", "keep", "remaining", "row"}
INP_FIELDS := [?]string{"op", "fam", "owner", "expected", "apply", "expired", "old", "task", "marker", "exclusive", "fault", "localRow", "blocked"}
ROW_FIELDS := [?]string{"updated", "running"}
FAM_FIELDS := [?]string{"rev", "terminal", "present", "kept"}

// The model measures age in whole hours against this tick.
HOURS :: 1

Op :: enum u8 {
	Init,
	Acquire,
	Reopen,
	Race,
	Reconcile,
	Prune,
	Sqlite_Touch,
	Sqlite_Reconcile,
}

Action :: struct {
	op:                                             Op,
	fam, owner:                                     int,
	expected:                                       u64,
	apply, expired, old, task, exclusive, faulted: bool,
	local_row, blocked:                             bool,
	marker:                                         sm.Marker,
}

Row :: struct {
	updated: u64,
	running: bool,
}

Family :: struct {
	rev:                     u64,
	terminal, present, kept: bool,
}

State :: struct {
	fams:      [2]Family,
	holder:    int,
	reason:    string,
	keep:      string,
	remaining: u64,
	row:       Row,
}

// The expected strings are compared by code so no decoded memory is borrowed.
Expected :: struct {
	fams:      [2]Family,
	holder:    int,
	reason:    int,
	keep:      int,
	remaining: u64,
	row:       Row,
}

REASONS := [?]string{"", "locked", "changed", "protected", "candidate", "absent", "kept", "limit", "eligible", "lockedOrRetired"}
KEEPS := [?]string{"", "artifactRootNotBoundToStore", "artifactOwnedByAnotherStore", "artifactOwnerUnreadable"}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

code_of :: proc(table: []string, text: string) -> int {
	for entry, i in table {
		if entry == text {
			return i
		}
	}
	return -1
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if n < 0 || n > 8 {
		return 0, fault("integer out of range")
	}
	return n, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	q.require_exact_fields(rec, INP_FIELDS[:]) or_return
	switch get_str(rec, "op") or_return {
	case "init":
		act.op = .Init
	case "acquire":
		act.op = .Acquire
	case "reopen":
		act.op = .Reopen
	case "race":
		act.op = .Race
	case "reconcile":
		act.op = .Reconcile
	case "prune":
		act.op = .Prune
	case "sqliteTouch":
		act.op = .Sqlite_Touch
	case "sqliteReconcile":
		act.op = .Sqlite_Reconcile
	case:
		return act, fault("unknown operation")
	}
	switch get_str(rec, "marker") or_return {
	case "absent":
		act.marker = .Absent
	case "matched":
		act.marker = .Match
	case "foreign":
		act.marker = .Foreign
	case "unreadable":
		act.marker = .Unreadable
	case:
		return act, fault("unknown marker")
	}
	act.fam = int(get_int(rec, "fam") or_return)
	if act.fam > 1 {
		return act, fault("unknown family")
	}
	act.owner = int(get_int(rec, "owner") or_return)
	act.expected = u64(get_int(rec, "expected") or_return)
	act.apply = get_bool(rec, "apply") or_return
	act.expired = get_bool(rec, "expired") or_return
	act.old = get_bool(rec, "old") or_return
	act.task = get_bool(rec, "task") or_return
	act.exclusive = get_bool(rec, "exclusive") or_return
	act.faulted = get_bool(rec, "fault") or_return
	act.local_row = get_bool(rec, "localRow") or_return
	act.blocked = get_bool(rec, "blocked") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	list, le := q.expect_list(q.field_value(row, "fams"))
	if le != nil {
		return e, q.in_field(le, "fams")
	}
	if len(list) != 2 {
		return e, fault("two families required")
	}
	for item, i in list {
		rec := q.expect_record(item) or_return
		q.require_exact_fields(rec, FAM_FIELDS[:]) or_return
		e.fams[i].rev = u64(get_int(rec, "rev") or_return)
		e.fams[i].terminal = get_bool(rec, "terminal") or_return
		e.fams[i].present = get_bool(rec, "present") or_return
		e.fams[i].kept = get_bool(rec, "kept") or_return
	}
	e.holder = int(get_int(row, "holder") or_return)
	e.reason = code_of(REASONS[:], get_str(row, "reason") or_return)
	e.keep = code_of(KEEPS[:], get_str(row, "keep") or_return)
	if e.reason < 0 || e.keep < 0 {
		return e, fault("unknown outcome")
	}
	e.remaining = u64(get_int(row, "remaining") or_return)
	stored, se := q.expect_record(q.field_value(row, "row"))
	if se != nil {
		return e, q.in_field(se, "row")
	}
	q.require_exact_fields(stored, ROW_FIELDS[:]) or_return
	e.row.updated = u64(get_int(stored, "updated") or_return)
	e.row.running = get_bool(stored, "running") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{
		fams = {{rev = 1, present = true}, {rev = 1, terminal = true, present = true}},
		remaining = 1,
		row = {updated = 1, running = true},
	}
	return true
}

fence_of :: proc(s: ^State, a: Action) -> sm.Fence {
	revision := s.fams[a.fam].rev
	expected := a.expected
	when MUTANT == "stale" {
		expected = revision
	}
	return {owner_held = s.holder != 0 && s.holder == a.owner, expected_revision = expected, revision = revision}
}

clock_of :: proc(a: Action) -> sm.Clock {
	return {same_boot = true, tick_ms = 1, now_ms = u64(1) + (u64(sm.MS_PER_HOUR) if a.old else u64(0))}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	s.reason, s.keep = "", ""
	switch a.op {
	case .Init:
		return false
	case .Sqlite_Touch:
		if !s.row.running {
			return false
		}
		s.row.updated += 1
	case .Sqlite_Reconcile:
		unchanged := a.expected == s.row.updated
		when MUTANT == "sqlite_fence" {
			unchanged = true
		}
		// A stalled row differs from a running selection in status too.
		d := sm.sqlite_reconcile_decide({
			local_owner = a.local_row, locked = a.blocked, expected_running = true,
			observed_running = s.row.running, status_unchanged = true,
			updated_at_unchanged = unchanged, old_enough_utc = a.old, apply = a.apply,
		})
		switch d.reason {
		case .Protected:
			s.reason = "protected"
		case .Candidate:
			s.reason = "candidate"
		case .Changed:
			s.reason = "changed"
		case .Locked_Or_Retired:
			s.reason = "lockedOrRetired"
		}
		if d.commit {
			s.row.updated += 1
			s.row.running = false
		}
	case .Acquire:
		if s.holder != 0 {
			return false
		}
		s.holder = a.owner
	case .Reopen:
		s.holder = 0
	case .Race:
		if s.holder != 0 || s.fams[a.fam].terminal {
			return false
		}
		s.fams[a.fam].rev += 1
		s.fams[a.fam].terminal = true
	case .Reconcile:
		fam := &s.fams[a.fam]
		d := sm.reconcile_decide({
			fence = fence_of(s, a), clock = clock_of(a), hours = HOURS, terminal = fam.terminal,
			supported = true, idle = true, task_free = !a.task, timeout_next = a.expired, apply = a.apply,
		})
		switch d.reason {
		case .Protected:
			s.reason = "protected"
		case .Candidate:
			s.reason = "candidate"
		case .Changed:
			s.reason = "changed"
		case .Locked:
			s.reason = "locked"
		}
		if d.commit {
			fam.rev += 1
			fam.terminal = true
		}
	case .Prune:
		fam := &s.fams[a.fam]
		marker := a.marker
		when MUTANT == "marker" {
			if marker == .Foreign {
				marker = .Match
			}
		}
		d := sm.prune_decide({
			fence = fence_of(s, a), clock = clock_of(a), hours = HOURS, terminal = fam.terminal,
			supported = true, independent = true, task_free = !a.task, selected = true,
			present = fam.present, marker = marker, exclusive_layout = a.exclusive,
			remaining = s.remaining, apply = a.apply,
		})
		switch d.reason {
		case .Protected:
			s.reason = "protected"
		case .Changed:
			s.reason = "changed"
		case .Locked:
			s.reason = "locked"
		case .Absent:
			s.reason = "absent"
		case .Kept:
			s.reason = "kept"
			s.keep = sm.keep_text(d.keep)
			fam.kept = fam.kept || a.apply
		case .Over_Limit:
			s.reason = "limit"
		case .Eligible:
			s.reason = "eligible"
		}
		s.remaining = d.remaining
		if d.remove && !a.faulted {
			fam.present, fam.kept = false, false
		}
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "holder", e.holder, s.holder)
	ok = q.check_field(diffs, "reason", e.reason, code_of(REASONS[:], s.reason)) && ok
	ok = q.check_field(diffs, "keep", e.keep, code_of(KEEPS[:], s.keep)) && ok
	ok = q.check_field(diffs, "remaining", e.remaining, s.remaining) && ok
	ok = q.check_field(diffs, "fams", true, e.fams == s.fams) && ok
	ok = q.check_field(diffs, "row", true, e.row == s.row) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Acquire:
		return "acquire"
	case .Reopen:
		return "reopen"
	case .Race:
		return "race"
	case .Reconcile:
		return "reconcile"
	case .Prune:
		return "prune"
	case .Sqlite_Touch:
		return "sqliteTouch"
	case .Sqlite_Reconcile:
		return "sqliteReconcile"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "sessionmaintenance",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
