package main

// ITF replay runner for odin/pdfwrite/publish.qnt.
//
// This package imports pdfwrite from outside and feeds only the recorded
// inputs (op, parts, ok) to the production `pub_step`, the decision that the
// write shell obeys before it renames anything. The expected phase, error,
// counts and flags come from the trace and are never used to compute the
// answer. Trace text is untrusted: every name is decoded to an enum and every
// integer is range checked.
//
// A build with -define:PDF_WRITE_MUTANT=N compiles the production decision
// with seeded defect N. verify:pdf-write requires the replay to reject the
// matching named trace at the intended step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import pdfwrite ".."

STATE_VARS := [?]string{"inp", "phase", "err", "want", "staged", "stageExists", "mayCommit", "committed"}
INP_FIELDS := [?]string{"op", "parts", "ok"}

MAX_SMALL :: 1_000_000

Action :: struct {
	is_init:  bool,
	is_check: bool, // a model assertion: no production call
	input:    pdfwrite.Pub_Input,
}

Expected :: struct {
	phase, err:                           string,
	want, staged:                         i64,
	stage_exists, may_commit, committed: bool,
}

State :: struct {
	pub: pdfwrite.Pub_State,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_small :: proc(r: q.Record, name: string, lo: i64) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if n < lo || n > MAX_SMALL {
		return 0, fault("number out of range")
	}
	return n, nil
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

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

enum_of :: proc($E: typeid, s: string, detail: string) -> (E, q.Decode_Error) {
	v, ok := reflect.enum_from_name(E, s)
	if !ok {
		return {}, fault(detail)
	}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := get_str(inp, "op") or_return
	if op == "init" {
		act.is_init = true
	} else if op == "check" {
		act.is_check = true
	} else {
		act.input.op = enum_of(pdfwrite.Pub_Op, op, "unknown operation") or_return
	}
	parts := get_small(inp, "parts", 0) or_return
	act.input.parts = u32(parts)
	act.input.ok = get_bool(inp, "ok") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.phase = get_str(row, "phase") or_return
	e.err = get_str(row, "err") or_return
	if _, ok := reflect.enum_from_name(pdfwrite.Pub_Phase, e.phase); !ok {
		return e, fault("unknown expected phase")
	}
	if _, ok := reflect.enum_from_name(pdfwrite.Pub_Err, e.err); !ok {
		return e, fault("unknown expected error")
	}
	e.want = get_small(row, "want", 0) or_return
	e.staged = get_small(row, "staged", 0) or_return
	e.stage_exists = get_bool(row, "stageExists") or_return
	e.may_commit = get_bool(row, "mayCommit") or_return
	e.committed = get_bool(row, "committed") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if !a.is_init {
		return false
	}
	s.pub = pdfwrite.pub_init()
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.is_init {
		return false
	}
	if a.is_check {
		return true
	}
	s.pub = pdfwrite.pub_step(s.pub, a.input)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	p := s.pub
	ok := q.check_field(diffs, "phase", e.phase, fmt.tprintf("%v", p.phase))
	ok = q.check_field(diffs, "err", e.err, fmt.tprintf("%v", p.err)) && ok
	ok = q.check_field(diffs, "want", e.want, i64(p.want)) && ok
	ok = q.check_field(diffs, "staged", e.staged, i64(p.staged)) && ok
	ok = q.check_field(diffs, "stageExists", e.stage_exists, p.stage_exists) && ok
	ok = q.check_field(diffs, "mayCommit", e.may_commit, p.may_commit) && ok
	ok = q.check_field(diffs, "committed", e.committed, p.committed) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	if a.is_init {
		return "init"
	}
	if a.is_check {
		return "check"
	}
	return fmt.tprintf("%v", a.input.op)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "pdfwrite-publish",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
