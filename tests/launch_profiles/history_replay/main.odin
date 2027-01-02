package main

// ITF replay runner for odin/runhost/profile_history.qnt. Every action runs the
// production workflow CLI entry on a mapped synthetic store and observes the
// printed bytes, the exit code, the store inventory and the launch log.
// HISTORY_FIXTURES holds fx1 .. fx9 with `store`, `rid`, `grant`, `log` and
// `expected`. A missing fixture is a replay fault.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import runhost "../../../odin/runhost"

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"outcome", "writes", "launches"}
INP_FIELDS := [?]string{"op", "fx"}

Action :: struct {
	op: string,
	fx: i64,
}

Expected :: struct {
	outcome:          string,
	writes, launches: i64,
}

State :: struct {
	outcome:          string, // always a literal
	writes, launches: i64,
	initialized:      bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.fx = q.expect_int(q.field_value(inp, "fx"), i64) or_return
	switch act.op {
	case "init":
		if act.fx != 0 {
			return act, fault("init takes no fixture")
		}
	case "status", "resume", "cancel":
		if act.fx < 1 || act.fx > 9 {
			return act, fault("unknown fixture")
		}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.outcome = q.expect_string(q.field_value(st, "outcome")) or_return
	e.writes = q.expect_int(q.field_value(st, "writes"), i64) or_return
	e.launches = q.expect_int(q.field_value(st, "launches"), i64) or_return
	return
}

read_text :: proc(path: string) -> (string, bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return string(data), err == nil
}

// One line per entry: relative path, identity, size and the raw content. The
// random replay takes tens of thousands of snapshots in an unoptimized build,
// so the bytes are compared directly instead of hashed.
inventory :: proc(dir, rel: string, lines: ^[dynamic]string) -> bool {
	handle := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if handle == nil {
		return false
	}
	defer posix.closedir(handle)
	for {
		entry := posix.readdir(handle)
		if entry == nil {
			return true
		}
		name := strings.clone(string(cstring(rawptr(&entry.d_name[0]))), context.temp_allocator)
		if name == "." || name == ".." {
			continue
		}
		path := fmt.tprintf("%s/%s", dir, name)
		sub := fmt.tprintf("%s/%s", rel, name)
		info: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &info) != .OK {
			return false
		}
		directory := u32(transmute(posix._mode_t)info.st_mode) & 0o170000 == 0o040000
		content: string
		if !directory {
			content = read_text(path) or_return
		}
		append(lines, fmt.tprintf("%s %d %d %s", sub, u64(info.st_ino), i64(info.st_size), content))
		if directory && !inventory(path, sub, lines) {
			return false
		}
	}
}

snapshot :: proc(store: string) -> (lines: [dynamic]string, ok: bool) {
	lines = make([dynamic]string, context.temp_allocator)
	ok = inventory(store, "", &lines)
	slice.sort(lines[:])
	return
}

changed :: proc(before, after: []string) -> i64 {
	n: i64 = 0
	for line in after {
		if !slice.contains(before, line) {
			n += 1
		}
	}
	for line in before {
		if !slice.contains(after, line) {
			n += 1
		}
	}
	return min(n, 1)
}

launch_count :: proc(path: string) -> int {
	text, ok := read_text(path)
	return strings.count(text, "\n") if ok else 0
}

// Run the CLI entry with stdout redirected into `capture`.
invoke :: proc(verb: string, args: []string, capture: string) -> (code: int, printed: string, ok: bool) {
	path := strings.clone_to_cstring(capture, context.temp_allocator)
	fd := posix.open(path, {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return
	}
	defer posix.close(fd)
	saved := posix.dup(posix.FD(1))
	if saved < 0 {
		return
	}
	defer posix.close(saved)
	if posix.dup2(fd, posix.FD(1)) < 0 {
		return
	}
	code = runhost.process_main(verb, args)
	if posix.dup2(saved, posix.FD(1)) < 0 {
		return
	}
	printed, ok = read_text(capture)
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "init" {
		return false
	}
	s^ = State{outcome = "blank", initialized = true}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	base := os.get_env("HISTORY_FIXTURES", context.temp_allocator)
	if len(base) == 0 {
		return false
	}
	dir := fmt.tprintf("%s/fx%d", base, action.fx)
	rid := read_text(fmt.tprintf("%s/rid", dir)) or_return
	rid = strings.trim_space(rid)
	if _, parsed := strconv.parse_u64(rid); !parsed {
		return false
	}
	grant := read_text(fmt.tprintf("%s/grant", dir)) or_return
	log := read_text(fmt.tprintf("%s/log", dir)) or_return
	log = strings.trim_space(log)
	expected := read_text(fmt.tprintf("%s/expected", dir)) or_return
	store := fmt.tprintf("%s/store", dir)

	args := make([dynamic]string, context.temp_allocator)
	append(&args, "--store", store, "--run-id", rid)
	if action.op == "resume" {
		for line in strings.split_lines(strings.trim_space(grant), context.temp_allocator) {
			append(&args, line)
		}
	}
	before := snapshot(store) or_return
	launched := launch_count(log)
	code, printed := invoke(action.op, args[:], fmt.tprintf("%s/capture", dir)) or_return
	after := snapshot(store) or_return
	s.writes = changed(before[:], after[:])
	s.launches = i64(launch_count(log) - launched)
	// A cancel of a succeeded run prints its view and exits 1.
	viewed := 1 if action.op == "cancel" else 0
	switch {
	case code == viewed && printed == expected:
		s.outcome = "view"
	case code != 0 && printed == "":
		s.outcome = "refused"
	case:
		s.outcome = "other"
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "launches", e.launches, s.launches) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "profile-history",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
