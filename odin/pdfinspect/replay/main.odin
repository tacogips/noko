package main

// ITF replay runner for odin/pdfinspect/publish.qnt.
//
// This package imports pdfinspect from outside and feeds only the recorded
// inputs (op, used, files, bytes, ok) to the production `pub_step`, the same
// decision that `extract` obeys before it renames a directory. The expected
// phase, remaining budget, counts, permission to rename, committed flag and
// error come from the trace and are never used to compute the answer.
//
// Trace text is untrusted. Every name is decoded to an enum, every integer is
// range checked and nothing from a trace is printed as text.
//
// A build with -define:PDF_INSPECT_MUTANT=N compiles the production decision
// with seeded defect N. verify:pdf-inspection requires the replay to reject
// the matching named trace at the intended step.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import pdfinspect ".."

STATE_VARS := [?]string{"inp", "phase", "err", "remaining", "files", "staged", "verified", "mayRename", "committed"}
INP_FIELDS := [?]string{"op", "used", "files", "bytes", "ok"}

// The remaining budget starts at the 16 MiB cap, so the bound is that cap.
MAX_SMALL :: 16_777_216

Action :: struct {
	is_init:  bool,
	is_check: bool, // a model assertion: no production call
	input:    pdfinspect.Pub_Input,
}

Expected :: struct {
	phase:                         string,
	err:                           string,
	remaining, files, staged, verified: i64,
	may_rename, committed:         bool,
}

State :: struct {
	pub: pdfinspect.Pub_State,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_u64 :: proc(r: q.Record, name: string) -> (v: u64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), u64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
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
		act.input.op = enum_of(pdfinspect.Pub_Op, op, "unknown operation") or_return
		if act.input.op == .Init {
			return act, fault("init is not a step")
		}
	}
	act.input.used = get_u64(inp, "used") or_return
	act.input.files = get_u64(inp, "files") or_return
	act.input.bytes = get_u64(inp, "bytes") or_return
	act.input.ok = get_bool(inp, "ok") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.phase = get_str(row, "phase") or_return
	e.err = get_str(row, "err") or_return
	if _, ok := reflect.enum_from_name(pdfinspect.Pub_Phase, e.phase); !ok {
		return e, fault("unknown expected phase")
	}
	if _, ok := reflect.enum_from_name(pdfinspect.Pub_Err, e.err); !ok {
		return e, fault("unknown expected error")
	}
	e.remaining = get_small(row, "remaining", 0) or_return
	e.files = get_small(row, "files", 0) or_return
	e.staged = get_small(row, "staged", 0) or_return
	e.verified = get_small(row, "verified", 0) or_return
	e.may_rename = get_bool(row, "mayRename") or_return
	e.committed = get_bool(row, "committed") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if !a.is_init {
		return false
	}
	s.pub = pdfinspect.pub_init()
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.is_init {
		return false
	}
	if a.is_check {
		return true
	}
	s.pub = pdfinspect.pub_step(s.pub, a.input)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	p := s.pub
	ok := q.check_field(diffs, "phase", e.phase, fmt.tprintf("%v", p.phase))
	ok = q.check_field(diffs, "err", e.err, fmt.tprintf("%v", p.err)) && ok
	ok = q.check_field(diffs, "remaining", e.remaining, i64(p.remaining)) && ok
	ok = q.check_field(diffs, "files", e.files, i64(p.files)) && ok
	ok = q.check_field(diffs, "staged", e.staged, i64(p.staged)) && ok
	ok = q.check_field(diffs, "verified", e.verified, i64(p.verified)) && ok
	ok = q.check_field(diffs, "mayRename", e.may_rename, p.may_rename) && ok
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
		name            = "pdfinspect-publish",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
