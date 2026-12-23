// Replays Quint traces of odin/searchindex/model.qnt through the production
// pure decisions of odin/searchindex/policy. The driver sees only the decoded
// action inputs. It keeps its own world, derives every policy input from it,
// calls the shipped decisions and compares the head, both source cursors, the
// live keys, the pins, the generations, the status and the visible IDs with
// the trace initially and after every step. No SQLite, store or CLI is linked.
package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import policy "../policy"

KEYS :: 3

Src :: struct {
	ver, img: u64,
}

World :: struct {
	s:       [2]Src,
	present: [KEYS]bool,
	content: [KEYS]u64,
	perm:    [2]u64,
	epoch:   u64,
	active:  bool,
}

Head :: struct {
	exists:  bool,
	gen:     u64,
	s:       [2]Src,
	epoch:   u64,
	keys:    [KEYS]bool,
	content: [KEYS]u64,
}

Shadow :: struct {
	on:               bool,
	gen, base, mode:  u64,
	target:           Head,
	lit, word:        [KEYS]bool,
	litdone, worddone: bool,
}

Action :: struct {
	op:   string,
	a, b: u64,
}

Expected :: struct {
	head:                  Head,
	sh_on, litdone, worddone: bool,
	gens:                  [dynamic]u64,
	nextgen, pin:          u64,
	visible:               [dynamic]u64,
	status:                string,
}

Replay_State :: struct {
	w:       World,
	head:    Head,
	sh:      Shadow,
	gens:    [dynamic]u64,
	nextgen: u64,
	pin:     u64,
	pinv:    Head,
	visible: [dynamic]u64,
	status:  string,
	started: bool,
}

steps, runs: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "a", "b"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.a = num(r, "a") or_return
	v.b = num(r, "b") or_return
	if v.a > 2 || v.b > 2 {return {}, bad("input outside model")}
	return v, nil
}

bool_keys :: proc(r: q.Record, field: string) -> (out: [KEYS]bool, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, field)) or_return
	if len(list) != KEYS {return {}, bad("key list length")}
	for x, i in list {out[i] = q.expect_bool(x) or_return}
	return out, nil
}

decode_head :: proc(v: q.Value) -> (h: Head, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, {"exists", "gen", "s", "epoch", "keys", "content"}) or_return
	h.exists = flag(r, "exists") or_return
	h.gen = num(r, "gen") or_return
	h.epoch = num(r, "epoch") or_return
	h.keys = bool_keys(r, "keys") or_return
	srcs := q.expect_list(q.field_value(r, "s")) or_return
	if len(srcs) != 2 {return {}, bad("source list length")}
	for x, i in srcs {
		sr := q.expect_record(x) or_return
		q.require_exact_fields(sr, {"ver", "img"}) or_return
		h.s[i].ver = num(sr, "ver") or_return
		h.s[i].img = num(sr, "img") or_return
	}
	content := q.expect_list(q.field_value(r, "content")) or_return
	if len(content) != KEYS {return {}, bad("content length")}
	for x, i in content {h.content[i] = q.expect_int(x, u64) or_return}
	return h, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"w", "head", "sh", "gens", "nextgen", "pin", "pinv", "visible"}) or_return
	e.head = decode_head(q.field_value(r, "head")) or_return
	sh := q.expect_record(q.field_value(r, "sh")) or_return
	q.require_exact_fields(sh, {"on", "gen", "base", "mode", "target", "lit", "word", "litdone", "worddone"}) or_return
	e.sh_on = flag(sh, "on") or_return
	e.litdone = flag(sh, "litdone") or_return
	e.worddone = flag(sh, "worddone") or_return
	e.nextgen = num(r, "nextgen") or_return
	e.pin = num(r, "pin") or_return
	e.gens = make([dynamic]u64, a)
	gens := q.expect_list(q.field_value(r, "gens")) or_return
	for x in gens {append(&e.gens, q.expect_int(x, u64) or_return)}
	e.visible = make([dynamic]u64, a)
	vis := q.expect_list(q.field_value(r, "visible")) or_return
	for x in vis {append(&e.visible, q.expect_int(x, u64) or_return)}
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.started {
		delete(s.gens)
		delete(s.visible)
	}
	s^ = {}
	base := Src{1, 1}
	s.w = World {
		s       = {base, base},
		present = {true, true, true},
		content = {1, 1, 1},
		perm    = {1, 1},
		epoch   = 1,
		active  = true,
	}
	s.pinv.s = {base, base}
	s.head.s = {base, base}
	s.nextgen = 1
	s.status = "Ok"
	s.started = true
	return true
}

// --- inputs to the shipped decisions, derived from the replay's own world ---------

src_of :: proc(k: int) -> int {return 0 if k == 0 else 1}

eligible :: proc(w: ^World, k: int) -> bool {
	return w.present[k] && w.active && w.perm[src_of(k)] == 1
}

keys_now :: proc(w: ^World) -> (out: [KEYS]bool) {
	for k in 0 ..< KEYS {out[k] = eligible(w, k)}
	return
}

vector_of :: proc(s: [2]Src, epoch: u64) -> policy.Vector {
	v := policy.Vector {
		present   = {true, true},
		principal = 1,
		epoch     = epoch,
	}
	for i in 0 ..< 2 {
		v.version[i] = s[i].ver
		v.image[i][0] = u8(s[i].img)
		v.image[i][1] = u8(s[i].img >> 8)
	}
	return v
}

target_of :: proc(s: ^Replay_State, gen: u64) -> Head {
	return Head{exists = true, gen = gen, s = s.w.s, epoch = s.w.epoch, keys = keys_now(&s.w), content = s.w.content}
}

policy_head :: proc(h: Head) -> policy.Head {
	return policy.Head{exists = h.exists, generation = h.gen, vector = vector_of(h.s, h.epoch)}
}

has_gen :: proc(s: ^Replay_State, g: u64) -> bool {
	for x in s.gens {
		if x == g {return true}
	}
	return false
}

drop_gen :: proc(s: ^Replay_State, g: u64) {
	for i := 0; i < len(s.gens); i += 1 {
		if s.gens[i] == g {
			ordered_remove(&s.gens, i)
			return
		}
	}
}

publish_status :: proc(v: policy.Publish_Verdict) -> string {
	switch v {
	case .Publish: return "Ok"
	case .Incomplete: return "Incomplete"
	case .Pins: return "Pins"
	case .Grant: return "Grant"
	case .Base: return "Base"
	case .Cancelled: return "Cancelled"
	}
	return "Other"
}

capture :: proc(s: ^Replay_State, mode: u64) {
	switch {
	case s.sh.on: s.status = "Unavailable"
	case !s.w.active: s.status = "Denied"
	case:
		target := target_of(s, s.nextgen)
		if mode == 1 {
			switch policy.sync_verdict(policy_head(s.head), true, true, vector_of(target.s, target.epoch)) {
			case .Apply:
			case .Missing_Base:
				s.status = "Missing"
				return
			case .Bad_Format, .Bad_Binding, .Regression, .Changed_Image:
				s.status = "Refused"
				return
			}
		}
		base := u64(0)
		if s.head.exists {base = s.head.gen}
		s.sh = Shadow{on = true, gen = s.nextgen, base = base, mode = mode, target = target}
		append(&s.gens, s.nextgen)
		s.nextgen += 1
	}
}

// What a built mode holds: a key lives exactly when the complete walk lists it.
build_mode :: proc(s: ^Replay_State) -> (out: [KEYS]bool) {
	for k in 0 ..< KEYS {
		in_base := s.sh.mode == 1 && s.head.exists && s.head.keys[k]
		out[k] = policy.live_after(in_base, s.sh.target.keys[k])
	}
	return
}

publish :: proc(s: ^Replay_State) {
	if !s.sh.on {
		s.status = "Unavailable"
		return
	}
	sh := &s.sh
	base_gen := u64(0)
	if s.head.exists {base_gen = s.head.gen}
	check := policy.Publish_Check {
		literal_done = sh.litdone,
		word_done    = sh.worddone,
		verified     = (!sh.litdone || sh.lit == sh.target.keys) && (!sh.worddone || sh.word == sh.target.keys),
		pins_same    = sh.target.s == s.w.s,
		grant_same   = sh.target.epoch == s.w.epoch && s.w.active,
		base_same    = base_gen == sh.base,
	}
	verdict := policy.publish_verdict(check)
	before := policy_head(s.head)
	after := policy.next_head(before, sh.gen, vector_of(sh.target.s, sh.target.epoch), verdict)
	if after != before {s.head = sh.target}
	if verdict != .Publish {drop_gen(s, sh.gen)}
	s.status = publish_status(verdict)
	s.sh = {}
}

query :: proc(s: ^Replay_State, reader, scope: u64) {
	if reader == 1 && s.pin == 0 {
		s.status = "Unavailable"
		return
	}
	view := s.head if reader == 0 else s.pinv
	want := [2]bool{true, true}
	switch scope {
	case 1: want = {true, false}
	case 2: want = {false, true}
	}
	switch policy.read_verdict(policy_head(view), vector_of(s.w.s, s.w.epoch), want, s.w.active) {
	case .Allow:
	case .Missing:
		s.status = "Missing"
		return
	case .Revoked:
		s.status = "Revoked"
		return
	case .Stale:
		s.status = "Stale"
		return
	case .Widening:
		s.status = "Widening"
		return
	}
	for k in 0 ..< KEYS {
		in_request := want[src_of(k)] && eligible(&s.w, k)
		if policy.hit_allowed(view.keys[k], view.content[k] == s.w.content[k], in_request) {
			append(&s.visible, u64(k + 1))
		}
	}
}

cleanup :: proc(s: ^Replay_State) {
	if s.sh.on {
		s.status = "Unavailable"
		return
	}
	for i := len(s.gens) - 1; i >= 0; i -= 1 {
		g := s.gens[i]
		if policy.retire_verdict(true, s.head.exists && g == s.head.gen, g == s.pin) {
			ordered_remove(&s.gens, i)
		}
	}
}

bump :: proc(w: ^World, k: int, present: bool) {
	i := src_of(k)
	w.s[i].ver += 1
	w.s[i].img += 1
	w.present[k] = present
	w.content[k] += 1
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.visible)
	s.status = "Ok"
	k := int(a.a)
	switch a.op {
	case "add": bump(&s.w, k, true)
	case "edit": bump(&s.w, k, s.w.present[k])
	case "remove": bump(&s.w, k, false)
	case "replace": s.w.s[a.a % 2].img += 1
	case "rollback":
		if s.w.s[a.a % 2].ver == 0 {
			s.status = "Unavailable"
		} else {
			s.w.s[a.a % 2].ver -= 1
			s.w.s[a.a % 2].img += 1
		}
	case "revoke":
		s.w.active = false
		s.w.epoch += 1
	case "restore":
		s.w.active = true
		s.w.epoch += 1
	case "regrant":
		s.w.perm[a.a % 2] = a.b
		s.w.epoch += 1
	case "capture": capture(s, a.a)
	case "build_lit":
		if !s.sh.on || s.sh.litdone {
			s.status = "Unavailable"
		} else {
			s.sh.lit = build_mode(s)
			s.sh.litdone = true
		}
	case "build_word":
		if !s.sh.on || !s.sh.litdone || s.sh.worddone {
			s.status = "Unavailable"
		} else {
			s.sh.word = build_mode(s)
			s.sh.worddone = true
		}
	case "interrupt":
		if !s.sh.on {
			s.status = "Unavailable"
		} else {
			s.sh = {}
		}
	case "publish": publish(s)
	case "rival":
		s.head = target_of(s, s.nextgen)
		append(&s.gens, s.nextgen)
		s.nextgen += 1
	case "pin":
		if !s.head.exists || s.pin != 0 {
			s.status = "Unavailable"
		} else {
			s.pin = s.head.gen
			s.pinv = s.head
		}
	case "release":
		if s.pin == 0 {
			s.status = "Unavailable"
		} else {
			s.pin = 0
			s.pinv = {}
			s.pinv.s = {Src{1, 1}, Src{1, 1}}
		}
	case "query": query(s, a.a, a.b)
	case "cleanup": cleanup(s)
	case: return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "head_exists", e.head.exists, s.head.exists) && ok
	ok = q.check_field(diffs, "head_gen", e.head.gen, s.head.gen) && ok
	ok = q.check_field(diffs, "head_epoch", e.head.epoch, s.head.epoch) && ok
	// Both source cursors: the committed version and the image of each source.
	ok = q.check_field(diffs, "cursor_board", e.head.s[0], s.head.s[0]) && ok
	ok = q.check_field(diffs, "cursor_notes", e.head.s[1], s.head.s[1]) && ok
	ok = q.check_field(diffs, "head_keys", e.head.keys, s.head.keys) && ok
	ok = q.check_field(diffs, "pin", e.pin, s.pin) && ok
	ok = q.check_field(diffs, "nextgen", e.nextgen, s.nextgen) && ok
	ok = q.check_field(diffs, "shadow_on", e.sh_on, s.sh.on) && ok
	ok = q.check_field(diffs, "litdone", e.litdone, s.sh.litdone) && ok
	ok = q.check_field(diffs, "worddone", e.worddone, s.sh.worddone) && ok
	ok = q.check_list(diffs, "gens", e.gens[:], s.gens[:]) && ok
	ok = q.check_list(diffs, "visible", e.visible[:], s.visible[:]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup_state :: proc(s: ^Replay_State) {
	if s.started {
		delete(s.gens)
		delete(s.visible)
	}
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "searchindex", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup_state,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {os.exit(1)}
}
