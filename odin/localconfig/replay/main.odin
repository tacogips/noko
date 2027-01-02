package main

// ITF replay runner for odin/localconfig/model.qnt. Each trace row decodes its
// operation and inputs once from `inp` and the expected observables once from
// `s`. Operations run through the production localconfig API against a real
// private fixture directory; the disk is read back with the production
// inspect and the active snapshot with the production State, so nothing
// expected is copied into the runner state. Malformed rows, unknown
// operations and values outside the model alphabet are decode faults.
// Build with -define:LOCALCONFIG_FAULTS=true to replay failure injection.

import "core:mem"
import "core:os"
import "core:sys/posix"
import libc "core:c"
import q "../../../vendor/raven/quint-odin"
import lc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"present", "valid", "rev", "rs", "ar", "adm", "mrev", "mrs", "mar", "reason"}
INP_FIELDS := [?]string{"op", "ex", "key", "vl", "rev", "rs", "ar", "f"}

Action :: struct {
	op:                           string,
	ex, key, val, rev, rs, ar, f: i64,
}

Expected :: struct {
	present, valid, adm:                 bool,
	rev, rs, ar, mrev, mrs, mar:         i64,
	reason:                              string,
}

State :: struct {
	initialized: bool,
	root:        [posix.PATH_MAX + 1]u8,
	root_n:      int,
	loc:         lc.Locator,
	mem:         lc.State,
	reason:      string,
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

LEAF_IDS := [?]i64{0, 1, 2, 3, 10, 11}

leaf_ok :: proc(x: i64) -> bool {
	for id in LEAF_IDS {
		if id == x {return true}
	}
	return false
}

leaf_name :: proc(id: i64) -> string {
	switch id {
	case 1: return "alpha"
	case 2: return "beta"
	case 3: return "gamma"
	case 10: return "runs"
	case 11: return "artifacts"
	}
	return ""
}

leaf_id :: proc(name: string) -> i64 {
	switch name {
	case "": return 0
	case "alpha": return 1
	case "beta": return 2
	case "gamma": return 3
	case "runs": return 10
	case "artifacts": return 11
	}
	return -1
}

leaf_value :: proc(v: q.Value, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if !leaf_ok(x) {return 0, fault(detail)}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	if e2 := q.require_exact_fields(inp, INP_FIELDS[:]); e2 != nil {
		return act, q.in_field(e2, "inp")
	}
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, 9, "ex outside the model alphabet") or_return
	act.key = ranged(q.field_value(inp, "key"), 0, 2, "key outside the model alphabet") or_return
	act.val = leaf_value(q.field_value(inp, "vl"), "vl outside the model alphabet") or_return
	act.rev = ranged(q.field_value(inp, "rev"), 0, 5, "rev outside the model alphabet") or_return
	act.rs = leaf_value(q.field_value(inp, "rs"), "rs outside the model alphabet") or_return
	act.ar = leaf_value(q.field_value(inp, "ar"), "ar outside the model alphabet") or_return
	act.f = ranged(q.field_value(inp, "f"), 0, 4, "f outside the model alphabet") or_return
	switch act.op {
	case "start", "create", "create_uncertain", "corrupt", "reload", "reopen":
	case "create_fault", "set_fault":
		if act.f < 1 {return act, fault("fault operation needs a fault")}
		if act.op == "set_fault" && (act.key < 1 || act.val == 0) {return act, fault("set needs a key and value")}
	case "set", "set_uncertain":
		if act.key < 1 || act.val == 0 {return act, fault("set needs a key and value")}
	case "external":
		if act.rev < 1 {return act, fault("external needs a revision")}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.present = q.expect_bool(q.field_value(st, "present")) or_return
	e.valid = q.expect_bool(q.field_value(st, "valid")) or_return
	e.adm = q.expect_bool(q.field_value(st, "adm")) or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, 5, "rev outside the model alphabet") or_return
	e.rs = leaf_value(q.field_value(st, "rs"), "rs outside the model alphabet") or_return
	e.ar = leaf_value(q.field_value(st, "ar"), "ar outside the model alphabet") or_return
	e.mrev = ranged(q.field_value(st, "mrev"), 0, 5, "mrev outside the model alphabet") or_return
	e.mrs = leaf_value(q.field_value(st, "mrs"), "mrs outside the model alphabet") or_return
	e.mar = leaf_value(q.field_value(st, "mar"), "mar outside the model alphabet") or_return
	e.reason = q.expect_string(q.field_value(st, "reason")) or_return
	return
}

path_of :: proc(s: ^State, rest: string) -> cstring {
	n := copy(s.root[s.root_n:], rest)
	s.root[s.root_n + n] = 0
	return cstring(&s.root[0])
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {
		return false
	}
	s^ = State{}
	parent := posix.realpath(".raven", raw_data(s.root[:]))
	if parent == nil {return false}
	n := len(string(parent))
	n += copy(s.root[n:], "/lc replay-XXXXXX")
	s.root[n] = 0
	if posix.mkdtemp(raw_data(s.root[:])) == nil {return false}
	s.root_n = n
	loc, r := lc.resolve(string(s.root[:s.root_n]), "p")
	if r != .None {return false}
	s.loc = loc
	s.mem = lc.open_state(loc)
	s.reason = "none"
	s.initialized = true
	return true
}

settings_of :: proc(rev, rs, ar: i64) -> lc.Settings {
	st := lc.Settings{revision = u64(rev)}
	if rs != 0 {_ = lc.set_leaf(&st.run_store, leaf_name(rs))}
	if ar != 0 {_ = lc.set_leaf(&st.artifact_root, leaf_name(ar))}
	return st
}

// Replace the settings file the way a foreign writer would, bypassing the
// package, so reload and set meet states they did not produce.
write_foreign :: proc(s: ^State, data: []u8) -> bool {
	_ = posix.mkdir(path_of(s, "/p"), transmute(posix.mode_t)u16(0o700))
	_ = posix.unlink(path_of(s, "/p/settings"))
	fd := posix.open(path_of(s, "/p/settings"), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	defer posix.close(fd)
	if posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) != .OK {return false}
	return int(posix.write(fd, raw_data(data), libc.size_t(len(data)))) == len(data)
}

arm :: proc(f: lc.Fault) -> bool {
	when lc.FAULTS {
		lc.inject_fault(f)
		return true
	} else {
		return false
	}
}

key_of :: proc(id: i64) -> lc.Key {
	if id == 1 {return .Run_Store}
	return .Artifact_Root
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {
		return false
	}
	switch act.op {
	case "start":
		return false
	case "create":
		_, r := lc.init(&s.loc)
		s.reason = lc.reason_text(r)
	case "create_fault":
		if !arm(lc.Fault(act.f)) {return false}
		_, r := lc.init(&s.loc)
		s.reason = lc.reason_text(r)
	case "create_uncertain":
		if !arm(.Dir_Sync) {return false}
		_, r := lc.init(&s.loc)
		s.reason = lc.reason_text(r)
	case "set":
		_, r := lc.set(&s.loc, key_of(act.key), leaf_name(act.val), u64(act.ex))
		s.reason = lc.reason_text(r)
	case "set_fault":
		if !arm(lc.Fault(act.f)) {return false}
		_, r := lc.set(&s.loc, key_of(act.key), leaf_name(act.val), u64(act.ex))
		s.reason = lc.reason_text(r)
	case "set_uncertain":
		if !arm(.Dir_Sync) {return false}
		_, r := lc.set(&s.loc, key_of(act.key), leaf_name(act.val), u64(act.ex))
		s.reason = lc.reason_text(r)
	case "external":
		st := settings_of(act.rev, act.rs, act.ar)
		image: [lc.MAX_SETTINGS_BYTES]u8
		n := lc.render_settings(&st, &image)
		if !write_foreign(s, image[:n]) {return false}
		s.reason = "ok"
	case "corrupt":
		garbage := "garbage\n"
		if !write_foreign(s, transmute([]u8)garbage) {return false}
		s.reason = "ok"
	case "reload":
		s.reason = lc.reason_text(lc.reload(&s.mem))
	case "reopen":
		s.mem = lc.open_state(s.loc)
		s.reason = "ok"
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	disk, r := lc.inspect(&s.loc)
	present := r != .Missing
	valid := r == .None
	ok := q.check_field(diffs, "present", e.present, present)
	ok = q.check_field(diffs, "valid", e.valid, valid) && ok
	if valid {
		ok = q.check_field(diffs, "rev", e.rev, i64(disk.revision)) && ok
		ok = q.check_field(diffs, "rs", e.rs, leaf_id(lc.leaf_string(&disk.run_store))) && ok
		ok = q.check_field(diffs, "ar", e.ar, leaf_id(lc.leaf_string(&disk.artifact_root))) && ok
	}
	snap, adm := lc.current(&s.mem)
	ok = q.check_field(diffs, "adm", e.adm, adm) && ok
	if adm {
		ok = q.check_field(diffs, "mrev", e.mrev, i64(snap.settings.revision)) && ok
		ok = q.check_field(diffs, "mrs", e.mrs, leaf_id(lc.leaf_string(&snap.settings.run_store))) && ok
		ok = q.check_field(diffs, "mar", e.mar, leaf_id(lc.leaf_string(&snap.settings.artifact_root))) && ok
	} else {
		ok = q.check_field(diffs, "mrev", e.mrev, i64(0)) && ok
	}
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "localconfig",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
