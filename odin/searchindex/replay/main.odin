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
	available: bool,
}

World :: struct {
	s:       [2]Src,
	present: [KEYS]bool,
	content: [KEYS]u64,
	perm:    [2]u64,
	principal, epoch: u64,
	active:  bool,
}

Head :: struct {
	using binding: policy.Head,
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
	head, pinv, prior:      Head,
	w:                      World,
	target:                 Head,
	shadow_gen, shadow_base, shadow_mode: u64,
	pending:               bool,
	sh_on, litdone, worddone: bool,
	gens:                  []u64,
	nextgen, pin:          u64,
	visible:               []u64,
	status:                string,
}

Replay_State :: struct {
	w:       World,
	head:    Head,
	sh:      Shadow,
	gens:    [dynamic]u64,
	nextgen: u64,
	pin:     u64,
	pinv, prior: Head,
	pending: bool,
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

decode_sources :: proc(r: q.Record) -> (out: [2]Src, err: q.Decode_Error) {
	srcs := q.expect_list(q.field_value(r, "s")) or_return
	if len(srcs) != len(out) {return {}, bad("source list length")}
	for x, i in srcs {
		sr := q.expect_record(x) or_return
		q.require_exact_fields(sr, {"ver", "img", "available"}) or_return
		out[i].ver = num(sr, "ver") or_return
		out[i].img = num(sr, "img") or_return
		out[i].available = flag(sr, "available") or_return
	}
	return out, nil
}

decode_tokens :: proc(r: q.Record, field: string, $N: int) -> (out: [N]u64, err: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, field)) or_return
	if len(list) != N {return {}, bad("token list length")}
	for x, i in list {out[i] = q.expect_int(x, u64) or_return}
	return out, nil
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
	q.require_exact_fields(r, {"exists", "gen", "s", "principal", "epoch", "keys", "content"}) or_return
	h.exists = flag(r, "exists") or_return
	h.generation = num(r, "gen") or_return
	h.vector.epoch = num(r, "epoch") or_return
	h.vector.principal = num(r, "principal") or_return
	h.keys = bool_keys(r, "keys") or_return
	srcs := decode_sources(r) or_return
	for src, i in srcs {
		h.vector.version[i] = src.ver
		h.vector.present[i] = src.available
		token := src.img
		for &digit in h.vector.image[i][:8] {
			digit = u8(token % 256)
			token /= 256
		}
	}
	h.content = decode_tokens(r, "content", KEYS) or_return
	return h, nil
}

decode_world :: proc(value: q.Value) -> (w: World, err: q.Decode_Error) {
	r := q.expect_record(value) or_return
	q.require_exact_fields(r, {"s", "present", "content", "perm", "principal", "epoch", "active"}) or_return
	w.s = decode_sources(r) or_return
	w.present = bool_keys(r, "present") or_return
	w.content = decode_tokens(r, "content", KEYS) or_return
	w.perm = decode_tokens(r, "perm", 2) or_return
	w.principal = num(r, "principal") or_return
	w.epoch = num(r, "epoch") or_return
	w.active = flag(r, "active") or_return
	return w, nil
}

decode_ids :: proc(r: q.Record, field: string, a: mem.Allocator) -> (out: []u64, failure: q.Decode_Error) {
	list := q.expect_list(q.field_value(r, field)) or_return
	ids, err := make([]u64, len(list), a)
	if err != .None {return nil, bad("ID list allocation")}
	for x, i in list {ids[i] = q.expect_int(x, u64) or_return}
	return ids, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"w", "head", "sh", "gens", "nextgen", "pin", "pinv", "pending", "prior", "visible"}) or_return
	e.head = decode_head(q.field_value(r, "head")) or_return
	e.pinv = decode_head(q.field_value(r, "pinv")) or_return
	e.prior = decode_head(q.field_value(r, "prior")) or_return
	e.pending = flag(r, "pending") or_return
	e.w = decode_world(q.field_value(r, "w")) or_return
	sh := q.expect_record(q.field_value(r, "sh")) or_return
	q.require_exact_fields(sh, {"on", "gen", "base", "mode", "target", "lit", "word", "litdone", "worddone"}) or_return
	e.sh_on = flag(sh, "on") or_return
	e.litdone = flag(sh, "litdone") or_return
	e.worddone = flag(sh, "worddone") or_return
	e.target = decode_head(q.field_value(sh, "target")) or_return
	e.shadow_gen = num(sh, "gen") or_return
	e.shadow_base = num(sh, "base") or_return
	e.shadow_mode = num(sh, "mode") or_return
	// Decode staged keys, but observe them through verification on publish.
	_ = bool_keys(sh, "lit") or_return
	_ = bool_keys(sh, "word") or_return
	e.nextgen = num(r, "nextgen") or_return
	e.pin = num(r, "pin") or_return
	e.gens = decode_ids(r, "gens", a) or_return
	e.visible = decode_ids(r, "visible", a) or_return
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
	base := Src{1, 1, true}
	s.w = World {
		s       = {base, base},
		present = {true, true, true},
		content = {1, 1, 1},
		perm    = {1, 1},
		principal = 1,
		epoch   = 1,
		active  = true,
	}
	s.nextgen = 1
	s.status = "Ok"
	s.started = true
	return true
}

// --- inputs to the shipped decisions, derived from the replay's own world ---------

src_of :: proc(k: int) -> int {return 0 if k == 0 else 1}

eligible :: proc(w: ^World, k: int) -> bool {
	return w.present[k] && w.s[src_of(k)].available && w.active && w.perm[src_of(k)] == 1
}

keys_now :: proc(w: ^World) -> (out: [KEYS]bool) {
	for k in 0 ..< KEYS {out[k] = eligible(w, k)}
	return
}

vector_of :: proc(w: World) -> policy.Vector {
	v := policy.Vector{principal = w.principal, epoch = w.epoch}
	for src, i in w.s {
		v.present[i] = src.available
		v.version[i] = src.ver
		for byte in 0 ..< 8 {
			v.image[i][byte] = u8(src.img >> u32(8 * byte))
		}
	}
	return v
}

target_of :: proc(s: ^Replay_State, gen: u64) -> Head {
	return Head {
		binding = policy.Head{exists = true, generation = gen, vector = vector_of(s.w)},
		keys = keys_now(&s.w),
		content = s.w.content,
	}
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

capture :: proc(s: ^Replay_State, mode: u64) -> bool {
	switch {
	case s.sh.on: s.status = "Unavailable"
	case !s.w.active: s.status = "Denied"
	case:
		target := target_of(s, s.nextgen)
		if mode == 1 {
			switch policy.sync_verdict(s.head.binding, true, true, target.vector) {
			case .Apply:
			case .Missing_Base:
				s.status = "Missing"
				return true
			case .Bad_Format, .Bad_Binding, .Regression, .Changed_Image:
				s.status = "Refused"
				return true
			}
		}
		base := u64(0)
		if s.head.exists {base = s.head.generation}
		if _, err := append(&s.gens, s.nextgen); err != .None {return false}
		s.sh = Shadow{on = true, gen = s.nextgen, base = base, mode = mode, target = target}
		s.nextgen += 1
	}
	return true
}

// What a built mode holds: a key lives exactly when the complete walk lists it.
build_mode :: proc(s: ^Replay_State) -> (out: [KEYS]bool) {
	for k in 0 ..< KEYS {
		in_base := s.sh.mode == 1 && s.head.exists && s.head.keys[k]
		out[k] = policy.live_after(in_base, s.sh.target.keys[k])
	}
	return
}

publish :: proc(s: ^Replay_State, fault: u64) {
	if !s.sh.on {
		s.status = "Unavailable"
		return
	}
	sh := &s.sh
	base_gen := u64(0)
	if s.head.exists {base_gen = s.head.generation}
	now := vector_of(s.w)
	check := policy.Publish_Check {
		literal_done = sh.litdone,
		word_done    = sh.worddone,
		verified     = (!sh.litdone || sh.lit == sh.target.keys) && (!sh.worddone || sh.word == sh.target.keys),
		pins_same    = sh.target.vector.present == now.present &&
			sh.target.vector.version == now.version && sh.target.vector.image == now.image,
		grant_same   = sh.target.vector.principal == now.principal &&
			sh.target.vector.epoch == now.epoch && s.w.active,
		base_same    = base_gen == sh.base,
	}
	verdict := policy.publish_verdict(check)
	before := s.head
	after := policy.next_head(before.binding, sh.gen, sh.target.vector, verdict)
	if after == sh.target.binding {
		s.head = sh.target
	} else if after != before.binding {
		// Unknown bindings carry no inventory. The comparison rejects them on this step.
		s.head = Head{binding = after}
	}
	if verdict != .Publish {drop_gen(s, sh.gen)}
	s.status = publish_status(verdict)
	if verdict == .Publish && !policy.acknowledge_install(fault == 0) {
		s.pending = true
		s.prior = before
		s.status = "Uncertain"
	}
	s.sh = {}
}

query :: proc(s: ^Replay_State, reader, scope: u64) -> bool {
	if reader == 1 && s.pin == 0 {
		s.status = "Unavailable"
		return true
	}
	view := s.head if reader == 0 else s.pinv
	want := [2]bool{true, true}
	switch scope {
	case 1: want = {true, false}
	case 2: want = {false, true}
	}
	switch policy.read_verdict(view.binding, vector_of(s.w), want, s.w.active) {
	case .Allow:
	case .Missing:
		s.status = "Missing"
		return true
	case .Revoked:
		s.status = "Revoked"
		return true
	case .Stale:
		s.status = "Stale"
		return true
	case .Widening:
		s.status = "Widening"
		return true
	}
	for k in 0 ..< KEYS {
		in_request := want[src_of(k)] && eligible(&s.w, k)
		if policy.hit_allowed(view.keys[k], view.content[k] == s.w.content[k], in_request) {
			if _, err := append(&s.visible, u64(k + 1)); err != .None {return false}
		}
	}
	return true
}

cleanup :: proc(s: ^Replay_State) {
	if s.sh.on {
		s.status = "Unavailable"
		return
	}
	for i := len(s.gens) - 1; i >= 0; i -= 1 {
		g := s.gens[i]
		if policy.retire_verdict(true, s.head.exists && g == s.head.generation, g == s.pin) {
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

recover :: proc(s: ^Replay_State, a: Action) {
	if a.a == 1 {
		if a.b == 2 {
			s.status = "Refused"
			return
		}
		if a.b == 0 {s.head = s.prior}
		s.pin = 0
		s.pinv = {}
	}
	s.pending = false
	s.prior = {}
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	clear(&s.visible)
	s.status = "Ok"
	if s.pending {
		if a.op == "recover" {recover(s, a)} else {s.status = "Unavailable"}
		return true
	}
	k := int(a.a)
	switch a.op {
	case "recover": s.status = "Unavailable"
	case "principal": s.w.principal = a.a + 1
	case "source": s.w.s[a.a % 2].available = a.b == 1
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
	case "capture": return capture(s, a.a)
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
	case "publish": publish(s, a.a)
	case "rival":
		if _, err := append(&s.gens, s.nextgen); err != .None {return false}
		s.head = target_of(s, s.nextgen)
		s.nextgen += 1
	case "pin":
		if !s.head.exists || s.pin != 0 {
			s.status = "Unavailable"
		} else {
			s.pin = s.head.generation
			s.pinv = s.head
		}
	case "release":
		if s.pin == 0 {
			s.status = "Unavailable"
		} else {
			s.pin = 0
			s.pinv = {}
		}
	case "query": return query(s, a.a, a.b)
	case "cleanup": cleanup(s)
	case: return false
	}
	return true
}

Cursor :: struct {
	version: u64,
	image: [32]u8,
}

cursor :: proc(h: Head, i: int) -> Cursor {
	return Cursor{h.vector.version[i], h.vector.image[i]}
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "head_exists", e.head.exists, s.head.exists) && ok
	ok = q.check_field(diffs, "head_gen", e.head.generation, s.head.generation) && ok
	ok = q.check_field(diffs, "head_epoch", e.head.vector.epoch, s.head.vector.epoch) && ok
	// Both source cursors: the committed version and the image of each source.
	ok = q.check_field(diffs, "cursor_board", cursor(e.head, 0), cursor(s.head, 0)) && ok
	ok = q.check_field(diffs, "cursor_notes", cursor(e.head, 1), cursor(s.head, 1)) && ok
	ok = q.check_field(diffs, "head_principal", e.head.vector.principal, s.head.vector.principal) && ok
	ok = q.check_field(diffs, "head_presence", e.head.vector.present, s.head.vector.present) && ok
	ok = q.check_field(diffs, "head_keys", e.head.keys, s.head.keys) && ok
	ok = q.check_field(diffs, "head_content", e.head.content, s.head.content) && ok
	ok = q.check_field(diffs, "pinv", e.pinv, s.pinv) && ok
	ok = q.check_field(diffs, "pending", e.pending, s.pending) && ok
	ok = q.check_field(diffs, "prior", e.prior, s.prior) && ok
	ok = q.check_field(diffs, "world", e.w, s.w) && ok
	ok = q.check_field(diffs, "pin", e.pin, s.pin) && ok
	ok = q.check_field(diffs, "nextgen", e.nextgen, s.nextgen) && ok
	ok = q.check_field(diffs, "shadow_on", e.sh_on, s.sh.on) && ok
	ok = q.check_field(diffs, "shadow_gen", e.shadow_gen, s.sh.gen) && ok
	ok = q.check_field(diffs, "shadow_base", e.shadow_base, s.sh.base) && ok
	ok = q.check_field(diffs, "shadow_mode", e.shadow_mode, s.sh.mode) && ok
	ok = q.check_field(diffs, "shadow_target", e.target, s.sh.target) && ok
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
