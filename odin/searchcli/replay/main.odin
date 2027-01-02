// Replays Quint traces of odin/searchcli/model.qnt through the production pure
// decisions (publish_verdict, rank_of, key_make, ranks_valid). The expected
// values come only from the trace; the implementation is driven from the action
// inputs alone, with Checks derived from the driver's own world, and the status,
// shown key codes, last rank and invocation flags are compared.
package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sc ".."

Src :: struct {
	ver, epoch, perm, path, img: u64,
	busy, gone:                  bool,
}

Action :: struct {
	op:       string,
	src, arg: u64,
}

Expected :: struct {
	captured, built, cancelled: bool,
	shown:                      [dynamic]u64,
	top, published:             u64,
	status:                     string,
}

Replay_State :: struct {
	w:                           [2]Src,
	req, cap_ok:                 [2]bool,
	cap:                         [2]Src,
	captured, built, cancelled: bool,
	shown:                       [dynamic]u64,
	top, published:              u64,
	status:                      string,
	started:                     bool,
}

steps, runs: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "src", "arg"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.src = num(r, "src") or_return
	v.arg = num(r, "arg") or_return
	if v.src > 1 || v.arg > 2 {return {}, bad("input outside model")}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"w", "req", "cap", "captured", "built", "cancelled", "shown", "top", "published"}) or_return
	e.captured = q.expect_bool(q.field_value(r, "captured")) or_return
	e.built = q.expect_bool(q.field_value(r, "built")) or_return
	e.cancelled = q.expect_bool(q.field_value(r, "cancelled")) or_return
	e.top = num(r, "top") or_return
	e.published = num(r, "published") or_return
	e.shown = make([dynamic]u64, a)
	list := q.expect_list(q.field_value(r, "shown")) or_return
	for x in list {append(&e.shown, q.expect_int(x, u64) or_return)}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.started {delete(s.shown)}
	s^ = {}
	base := Src{ver = 1, epoch = 1, perm = 1, path = 1, img = 1}
	s.w = {base, base}
	s.cap = {base, base}
	s.req = {true, true}
	s.status = "Ok"
	s.started = true
	return true
}

reset :: proc(s: ^Replay_State) {
	s.captured, s.built, s.cancelled = false, false, false
}

any_req :: proc(s: ^Replay_State, f: proc(x: Src) -> bool) -> bool {
	for i in 0 ..< 2 {
		if s.req[i] && f(s.w[i]) {return true}
	}
	return false
}

is_busy :: proc(x: Src) -> bool {return x.busy}
is_gone :: proc(x: Src) -> bool {return x.gone}
is_revoked :: proc(x: Src) -> bool {return x.perm == 0}

status_name :: proc(f: sc.Failure) -> string {
	#partial switch f {
	case .None: return "Ok"
	case .Stale: return "Stale"
	case .Interrupted: return "Interrupted"
	case .Denied: return "Denied"
	case .Source: return "Source"
	case .Busy: return "Busy"
	}
	return "Other"
}

// The rows a captured source admits, as (key text, model code), built through
// the production key constructor and ordered by binary key comparison.
publish_rows :: proc(s: ^Replay_State) -> bool {
	Item :: struct {
		key:  sc.Key,
		code: u64,
	}
	items: [3]Item
	n := 0
	if s.req[0] && s.cap[0].perm == 1 {
		items[n] = Item{sc.key_make(.Item, 1), 1}
		n += 1
	}
	if s.req[1] && s.cap[1].perm == 1 {
		items[n] = Item{sc.key_make(.Note, 1), 2}
		n += 1
		items[n] = Item{sc.key_make(.Note, 2), 3}
		n += 1
	}
	for i in 1 ..< n {
		j := i
		for j > 0 && string(items[j].key.buf[:items[j].key.n]) < string(items[j - 1].key.buf[:items[j - 1].key.n]) {
			items[j], items[j - 1] = items[j - 1], items[j]
			j -= 1
		}
	}
	rows := make([]sc.Row, n)
	defer delete(rows)
	for i in 0 ..< n {
		rows[i] = sc.Row{doc_key = string(items[i].key.buf[:items[i].key.n]), rank = sc.rank_of(i)}
		append(&s.shown, items[i].code)
	}
	if !sc.ranks_valid(rows) {return false}
	if n > 0 {s.top = u64(rows[n - 1].rank)}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.shown)
	s.top = 0
	s.status = "Ok"
	i := a.src
	switch a.op {
	case "scope":
		if s.captured {
			s.status = "Unavailable"
		} else {
			switch a.arg {
			case 0: s.req = [2]bool{true, true}
			case 1: s.req = [2]bool{true, false}
			case: s.req = [2]bool{false, true}
			}
		}
	case "commit": s.w[i].ver += 1
	case "swap": s.w[i].path += 1
	case "replace": s.w[i].img += 1
	case "regrant":
		s.w[i].epoch += 1
		s.w[i].perm = a.arg
	case "busy": s.w[i].busy = a.arg == 1
	case "gone": s.w[i].gone = a.arg == 1
	case "cancel": s.cancelled = true
	case "capture":
		switch {
		case s.captured: s.status = "Unavailable"
		case any_req(s, is_busy):
			reset(s)
			s.status = status_name(.Busy)
		case any_req(s, is_gone):
			reset(s)
			s.status = status_name(.Source)
		case any_req(s, is_revoked):
			reset(s)
			s.status = status_name(.Denied)
		case:
			s.cap = s.w
			s.captured = true
		}
	case "build":
		switch {
		case !s.captured || s.built: s.status = "Unavailable"
		case s.cancelled:
			reset(s)
			s.status = status_name(.Interrupted)
		case: s.built = true
		}
	case "publish":
		if !s.built {
			s.status = "Unavailable"
			break
		}
		checks: [sc.SOURCE_COUNT]sc.Check
		for k in 0 ..< 2 {
			x, c := s.w[k], s.cap[k]
			checks[k] = sc.Check {
				complete     = !x.gone,
				active       = x.perm != 0,
				path_same    = c.path == x.path,
				image_same   = c.img == x.img,
				version_same = c.ver == x.ver,
				grant_same   = c.epoch == x.epoch && c.perm == x.perm,
			}
		}
		v := sc.publish_verdict(s.req, checks, s.cancelled)
		s.status = status_name(v)
		if v == .None {
			if !publish_rows(s) {
				s.status = "Invalid"
			}
			s.published += 1
		}
		reset(s)
	case: return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "captured", e.captured, s.captured) && ok
	ok = q.check_field(diffs, "built", e.built, s.built) && ok
	ok = q.check_field(diffs, "cancelled", e.cancelled, s.cancelled) && ok
	ok = q.check_field(diffs, "top", e.top, s.top) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_list(diffs, "shown", e.shown[:], s.shown[:]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.started {delete(s.shown)}
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "searchcli", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
