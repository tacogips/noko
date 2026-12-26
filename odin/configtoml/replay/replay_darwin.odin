package main

// ITF replay runner for odin/configtoml/configtoml.qnt. Each operation runs
// through the public configtoml procedures against a private home below the
// working directory's .raven, and the file is observed back from disk.

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import ct ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"file", "mode", "git", "target", "code"}
INP_FIELDS := [?]string{"op"}

TARGET_BYTES :: "keep-me"
CORRUPT_BYTES :: "[paths\nbad"
GIT_KEY :: "tools.git_executable"
GIT_VALUE :: "/usr/bin/git"

OPS := [?]string{
	"start", "path", "validate", "show", "init_no_force", "init_force", "set_valid",
	"set_clear_optional", "set_clear_required", "set_invalid", "ext_corrupt",
	"ext_chmod_loose", "ext_symlink", "ext_remove",
}

Action :: struct {
	op: string,
}

Expected :: struct {
	file:                    string,
	mode, git, target, code: i64,
}

State :: struct {
	arena:     virtual.Arena,
	allocator: mem.Allocator,
	home:      string,
	location:  ct.Location,
	code:      i64,
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	for known in OPS {
		if known == op {return Action{known}, nil}
	}
	return act, q.Decode_Fault{.Type_Mismatch, "unknown op", 0}
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	file := q.expect_string(q.field_value(s, "file")) or_return
	switch file {
	case "absent": e.file = "absent"
	case "valid": e.file = "valid"
	case "corrupt": e.file = "corrupt"
	case "loose": e.file = "loose"
	case "symlink": e.file = "symlink"
	case: return e, q.Decode_Fault{.Type_Mismatch, "unknown file state", 0}
	}
	e.mode = q.expect_int(q.field_value(s, "mode"), i64) or_return
	e.git = q.expect_int(q.field_value(s, "git"), i64) or_return
	e.target = q.expect_int(q.field_value(s, "target"), i64) or_return
	e.code = q.expect_int(q.field_value(s, "code"), i64) or_return
	return
}

cstr :: proc(s: ^State, parts: ..string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate(parts, s.allocator), s.allocator)
}

write_bytes :: proc(path: cstring, text: string) -> bool {
	_ = posix.unlink(path)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	defer posix.close(fd)
	if posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) != .OK {return false}
	return int(posix.write(fd, raw_data(text), uint(len(text)))) == len(text)
}

read_small :: proc(path: cstring) -> (string, bool) {
	fd := posix.open(path, {})
	if fd < 0 {return "", false}
	defer posix.close(fd)
	@(static)
	buf: [64]u8
	n := posix.read(fd, raw_data(buf[:]), len(buf))
	if n < 0 {return "", false}
	return string(buf[:n]), true
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "start" {return false}
	s^ = State{}
	if virtual.arena_init_growing(&s.arena) != nil {return false}
	s.allocator = virtual.arena_allocator(&s.arena)
	root: [posix.PATH_MAX + 1]u8
	if posix.realpath(".raven", raw_data(root[:])) == nil {return false}
	template := strings.concatenate({string(cstring(&root[0])), "/ct-replay-XXXXXX"}, s.allocator)
	buf := make([]u8, len(template) + 1, s.allocator)
	copy(buf, template)
	if posix.mkdtemp(raw_data(buf)) == nil {return false}
	s.home = string(buf[:len(template)])
	location, le := ct.resolve_config_path("", s.home, s.allocator)
	if le != .None {return false}
	s.location = location
	return write_bytes(cstr(s, s.home, "/target"), TARGET_BYTES)
}

// Directories for external writers, private like the ones init creates.
ensure_dirs :: proc(s: ^State) {
	for leaf in ([]string{"/.config", "/.config/noko"}) {
		_ = posix.mkdir(cstr(s, s.home, leaf), transmute(posix.mode_t)u16(0o700))
	}
}

admitted_code :: proc(s: ^State) -> i64 {
	return ct.admit_config(s.location, s.home, s.allocator).state == .Invalid ? 1 : 0
}

set_code :: proc(s: ^State, key, value: string) -> i64 {
	switch ct.set_config_key(s.location, s.home, key, value, s.allocator).status {
	case .Updated: return 0
	case .Usage: return 2
	case .Corrupt_Existing, .Write_Failed, .Write_Unconfirmed: return 1
	}
	return 1
}

write_code :: proc(s: ^State, force: bool) -> i64 {
	template, complete := ct.default_template(s.home, s.allocator)
	if !complete {return 1}
	return ct.write_config_atomic(s.location, template, force, s.allocator) == .None ? 0 : 1
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	path := cstr(s, s.location.path)
	switch act.op {
	case "path":
		// The path command inspects the name only and always succeeds.
		_ = ct.path_exists(s.location.path, s.allocator)
		s.code = 0
	case "validate", "show": s.code = admitted_code(s)
	case "init_no_force": s.code = write_code(s, false)
	case "init_force": s.code = write_code(s, true)
	case "set_valid": s.code = set_code(s, GIT_KEY, GIT_VALUE)
	case "set_clear_optional": s.code = set_code(s, GIT_KEY, "")
	case "set_clear_required": s.code = set_code(s, "paths.database", "")
	case "set_invalid": s.code = set_code(s, "paths.database", "relative.db")
	case "ext_corrupt":
		s.code = 0
		return write_bytes(path, CORRUPT_BYTES)
	case "ext_chmod_loose":
		s.code = 0
		return posix.chmod(path, transmute(posix.mode_t)u16(0o644)) == .OK
	case "ext_symlink":
		s.code = 0
		ensure_dirs(s)
		_ = posix.unlink(path)
		return posix.symlink(cstr(s, s.home, "/target"), path) == .OK
	case "ext_remove":
		s.code = 0
		return posix.unlink(path) == .OK
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	file := "absent"
	mode, git: i64
	info: posix.stat_t
	if posix.lstat(cstr(s, s.location.path), &info) == .OK {
		bits := u32(transmute(posix._mode_t)info.st_mode)
		if bits & 0o170000 == 0o120000 {
			file = "symlink"
		} else {
			mode = i64(bits & 0o7777)
			a := ct.admit_config(s.location, s.home, s.allocator)
			switch {
			case a.state == .Valid:
				file = "valid"
			case a.error.kind == .Insecure_Permissions:
				file = "loose"
			case:
				file = "corrupt"
			}
			if a.state == .Valid && a.config.paths.git_executable != nil {git = 1}
		}
	}
	bytes, read_ok := read_small(cstr(s, s.home, "/target"))
	target: i64 = read_ok && bytes == TARGET_BYTES ? 1 : 0
	ok := q.check_field(diffs, "file", e.file, file)
	ok = q.check_field(diffs, "mode", e.mode, mode) && ok
	// A loose file is never read, so its stored keys are not observable.
	if file != "loose" {ok = q.check_field(diffs, "git", e.git, git) && ok}
	ok = q.check_field(diffs, "target", e.target, target) && ok
	ok = q.check_field(diffs, "code", e.code, s.code) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(s: ^State) {
	if s.home != "" {
		for leaf in ([]string{"/.config/noko/config.toml", "/target"}) {
			_ = posix.unlink(cstr(s, s.home, leaf))
		}
		for leaf in ([]string{"/.config/noko", "/.config", ""}) {
			_ = posix.rmdir(cstr(s, s.home, leaf))
		}
	}
	virtual.arena_destroy(&s.arena)
	s^ = State{}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "configtoml",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
