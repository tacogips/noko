package main

// ITF replay runner for odin/configgraph/configuration.qnt. Each row decodes its
// operation and inputs once from `inp` and the expected observables once from
// `s`. Requests run through the public configgraph gate and the public
// localconfig admission and writer against a real private fixture, in the order
// the host uses. Actual values come from the inputs and the previous actual
// state only. Build with -define:LOCALCONFIG_FAULTS=true.

import "core:mem"
import "core:os"
import "core:sys/posix"
import libc "core:c"
import q "../../../vendor/raven/quint-odin"
import cg ".."
import lc "../../localconfig"

foreign import replay_libc "system:c"

@(default_calling_convention = "c")
foreign replay_libc {
	@(private, link_name = "flock")
	replay_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

TOP :: 99

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"grant", "attempts", "dispatches", "writes", "replaced", "confirmed", "replies", "disk", "held", "rev", "rs", "ar", "color", "reason"}
INP_FIELDS := [?]string{"op", "grant", "root", "name", "ex", "color", "rs", "ar"}

Action :: struct {
	op:                                    string,
	grant, root, name, ex, color, rs, ar: i64,
}

Expected :: struct {
	grant, attempts, dispatches, writes, replaced, confirmed, replies: i64,
	rev, rs, ar, color:                                               i64,
	held:                                                             bool,
	disk, reason:                                                     string,
}

State :: struct {
	initialized:                 bool,
	root:                        [posix.PATH_MAX + 1]u8,
	root_n:                      int,
	loc:                         lc.Locator,
	gate:                        cg.Gate,
	generation:                  u64,
	holding:                     bool,
	lock_fd:                     posix.FD,
	writes, replaced, confirmed: i64,
	reason:                      string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.grant = ranged(q.field_value(inp, "grant"), 0, 2, "grant outside the alphabet") or_return
	act.root = ranged(q.field_value(inp, "root"), 0, 3, "root outside the alphabet") or_return
	act.name = ranged(q.field_value(inp, "name"), 0, 2, "name outside the alphabet") or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, TOP, "ex outside the alphabet") or_return
	act.color = ranged(q.field_value(inp, "color"), 0, 3, "color outside the alphabet") or_return
	act.rs = ranged(q.field_value(inp, "rs"), 0, 1, "rs outside the alphabet") or_return
	act.ar = ranged(q.field_value(inp, "ar"), 0, 2, "ar outside the alphabet") or_return
	switch act.op {
	case "start", "seed", "hold", "release", "corrupt", "exhaust":
	case "launch":
		if act.grant < 1 {return act, fault("launch needs a grant")}
	case "request", "uncertain":
		if act.root < 1 || act.name < 1 {return act, fault("request needs a root and name")}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.grant = ranged(q.field_value(st, "grant"), 0, 2, "grant outside the alphabet") or_return
	e.attempts = q.expect_int(q.field_value(st, "attempts"), i64) or_return
	e.dispatches = q.expect_int(q.field_value(st, "dispatches"), i64) or_return
	e.writes = q.expect_int(q.field_value(st, "writes"), i64) or_return
	e.replaced = q.expect_int(q.field_value(st, "replaced"), i64) or_return
	e.confirmed = q.expect_int(q.field_value(st, "confirmed"), i64) or_return
	e.replies = q.expect_int(q.field_value(st, "replies"), i64) or_return
	e.disk = q.expect_string(q.field_value(st, "disk")) or_return
	e.held = q.expect_bool(q.field_value(st, "held")) or_return
	e.rev = q.expect_int(q.field_value(st, "rev"), i64) or_return
	e.rs = q.expect_int(q.field_value(st, "rs"), i64) or_return
	e.ar = q.expect_int(q.field_value(st, "ar"), i64) or_return
	e.color = q.expect_int(q.field_value(st, "color"), i64) or_return
	e.reason = q.expect_string(q.field_value(st, "reason")) or_return
	return
}

path_of :: proc(s: ^State, rest: string) -> cstring {
	n := copy(s.root[s.root_n:], rest)
	s.root[s.root_n + n] = 0
	return cstring(&s.root[0])
}

unlock :: proc(s: ^State) {
	if s.holding {
		posix.close(s.lock_fd)
		s.holding = false
	}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {
		return false
	}
	unlock(s)
	generation := s.generation
	s^ = State{}
	s.generation = generation
	parent := posix.realpath(".raven", raw_data(s.root[:]))
	if parent == nil {return false}
	n := len(string(parent))
	n += copy(s.root[n:], "/cfg replay-XXXXXX")
	s.root[n] = 0
	if posix.mkdtemp(raw_data(s.root[:])) == nil {return false}
	s.root_n = n
	loc, r := lc.resolve(string(s.root[:s.root_n]), "p")
	if r != .None {return false}
	s.loc = loc
	s.reason = "none"
	s.initialized = true
	return true
}

write_foreign :: proc(s: ^State, data: []u8) -> bool {
	_ = posix.mkdir(path_of(s, "/p"), transmute(posix.mode_t)u16(0o700))
	_ = posix.unlink(path_of(s, "/p/settings"))
	fd := posix.open(path_of(s, "/p/settings"), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	defer posix.close(fd)
	if posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) != .OK {return false}
	return int(posix.write(fd, raw_data(data), libc.size_t(len(data)))) == len(data)
}

write_settings :: proc(s: ^State, settings: lc.Settings) -> bool {
	value := settings
	image: [lc.MAX_SETTINGS_BYTES]u8
	n := lc.render_settings(&value, &image)
	return write_foreign(s, image[:n])
}

color_of :: proc(id: i64) -> lc.Color {
	switch id {
	case 1: return .Light
	case 2: return .Dark
	case 3: return .System
	}
	return .Unset
}

// Operator spellings, including letter case folding and one refused value.
color_input :: proc(id: i64) -> string {
	switch id {
	case 1: return "LIGHT"
	case 2: return "Dark"
	case 3: return "system"
	}
	return "blue"
}

arm_dir_sync :: proc() -> bool {
	when lc.FAULTS {
		lc.inject_fault(.Dir_Sync)
		return true
	} else {
		return false
	}
}

request :: proc(s: ^State, act: Action) -> bool {
	if s.gate.grant == .None {
		s.reason = "unlaunched"
		return true
	}
	if !cg.gate_reserve(&s.gate, s.generation) {
		s.reason = "spent"
		return true
	}
	kind: cg.Kind = .Mutation if act.root == 2 else .Query
	root: cg.Root = .Other
	if act.root == 1 {root = .Configuration}
	if act.root == 2 {root = .Update_Appearance}
	if !cg.gate_allows(&s.gate, s.generation, kind, root) {
		s.reason = "denied"
		return true
	}
	if root == .Configuration {
		if !cg.gate_dispatch(&s.gate, s.generation, kind, root) {return false}
		_, why := lc.inspect(&s.loc)
		_ = cg.gate_settle(&s.gate, s.generation, why == .None)
		if why == .None {_ = cg.gate_reply(&s.gate, s.generation)}
		s.reason = lc.reason_text(why)
		return true
	}
	name := "p" if act.name == 1 else "q"
	digits: [20]u8
	expected := max(u64) if act.ex == TOP else u64(act.ex)
	change, admitted := lc.admit_appearance("p", name, lc.format_u64(&digits, expected), color_input(act.color))
	if admitted != .None {
		s.reason = lc.reason_text(admitted)
		return true
	}
	if !cg.gate_dispatch(&s.gate, s.generation, kind, root) {return false}
	before, before_reason := lc.inspect(&s.loc)
	if act.op == "uncertain" && !arm_dir_sync() {return false}
	s.writes += 1
	got, why := lc.set_appearance(&s.loc, name, change)
	confirmed := why == .None && got.revision == change.expected + 1 && got.color == change.color
	_ = cg.gate_settle(&s.gate, s.generation, confirmed)
	if confirmed {
		s.confirmed += 1
		_ = cg.gate_reply(&s.gate, s.generation)
	}
	after, after_reason := lc.inspect(&s.loc)
	if before != after || before_reason != after_reason {s.replaced += 1}
	s.reason = lc.reason_text(why)
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {
		return false
	}
	switch act.op {
	case "seed":
		settings := lc.initial_settings()
		if act.rs == 1 {_ = lc.set_leaf(&settings.run_store, "alpha")}
		if act.ar == 2 {_ = lc.set_leaf(&settings.artifact_root, "beta")}
		settings.color = color_of(act.color)
		if !write_settings(s, settings) {return false}
		s.reason = "ok"
	case "launch":
		s.generation += 1
		if !cg.gate_init(&s.gate, cg.Grant(act.grant), s.generation) {return false}
		s.writes, s.replaced, s.confirmed = 0, 0, 0
		s.reason = "ok"
	case "request", "uncertain":
		return request(s, act)
	case "hold":
		fd := posix.open(path_of(s, "/p"), {})
		if fd < 0 || replay_flock(i32(fd), 2 | 4) != 0 {return false}
		s.lock_fd, s.holding = fd, true
		s.reason = "ok"
	case "release":
		unlock(s)
		s.reason = "ok"
	case "corrupt":
		garbage := "garbage\n"
		if !write_foreign(s, transmute([]u8)garbage) {return false}
		s.reason = "ok"
	case "exhaust":
		settings, r := lc.inspect(&s.loc)
		if r != .None {return false}
		settings.revision = max(u64)
		if !write_settings(s, settings) {return false}
		s.reason = "ok"
	case:
		return false
	}
	return true
}

leaf_id :: proc(name: string) -> i64 {
	switch name {
	case "": return 0
	case "alpha": return 1
	case "beta": return 2
	}
	return -1
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	disk, r := lc.inspect(&s.loc)
	state := "corrupt"
	rev, run_store, artifact_root, color: i64
	#partial switch r {
	case .None:
		state = "ok"
		rev = TOP if disk.revision == max(u64) else i64(disk.revision)
		run_store = leaf_id(lc.leaf_string(&disk.run_store))
		artifact_root = leaf_id(lc.leaf_string(&disk.artifact_root))
		color = i64(disk.color)
	case .Missing:
		state = "missing"
	case .Invalid:
	case:
		state = "unreadable"
	}
	ok := q.check_field(diffs, "grant", e.grant, i64(s.gate.grant))
	ok = q.check_field(diffs, "attempts", e.attempts, i64(s.gate.attempts)) && ok
	ok = q.check_field(diffs, "dispatches", e.dispatches, i64(s.gate.dispatches)) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "replaced", e.replaced, s.replaced) && ok
	ok = q.check_field(diffs, "confirmed", e.confirmed, s.confirmed) && ok
	ok = q.check_field(diffs, "replies", e.replies, i64(s.gate.replies)) && ok
	ok = q.check_field(diffs, "disk", e.disk, state) && ok
	ok = q.check_field(diffs, "held", e.held, s.holding) && ok
	ok = q.check_field(diffs, "rev", e.rev, rev) && ok
	ok = q.check_field(diffs, "rs", e.rs, run_store) && ok
	ok = q.check_field(diffs, "ar", e.ar, artifact_root) && ok
	ok = q.check_field(diffs, "color", e.color, color) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "configuration",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
