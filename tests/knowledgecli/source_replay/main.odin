// Execute catalogue traces against the public CLI. Pending commands are replayed
// synchronously at the actual post-scan pause, with observations taken there.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import cli "../../../odin/knowledgecli"
import q "../../../vendor/raven/quint-odin"

Operation :: enum { Invalid, Init, Create, Rotate, Revoke, List, Find, Test, Reopen, Begin, Finish }
OPERATIONS := [Operation]string{
	.Invalid = "", .Init = "init", .Create = "create", .Rotate = "rotate", .Revoke = "revoke",
	.List = "list", .Find = "find", .Test = "test", .Reopen = "reopen", .Begin = "begin", .Finish = "finish",
}
Status :: enum { Invalid, Ok, Pending, Missing, Revoked, Stale, Exists, IO, Indeterminate }
STATUSES := [Status]string{
	.Invalid = "", .Ok = "ok", .Pending = "pending", .Missing = "source-missing",
	.Revoked = "source-revoked", .Stale = "source-stale", .Exists = "source-exists",
	.IO = "source-io", .Indeterminate = "source-indeterminate",
}
Binding_State :: enum { Missing, Live, Revoked, Invalid }
BINDINGS := [Binding_State]string{.Missing = "missing", .Live = "live", .Revoked = "revoked", .Invalid = ""}

Input :: struct { op: Operation, alias, gen, scope, cut: u64 }
Binding :: struct { gen: u64, state: Binding_State, scope: u64 }
Expected :: struct {
	catalogue: [2]Binding,
	status: Status,
	gen: u64,
	ids: [2]u64,
	count: int,
}
Deferred :: struct { input: Input, expected: Expected }
Replay :: struct {
	path, image: string,
	status: string, // borrows the current step's temporary allocations
	output: string,
	pending: Input,
	queued: [64]Deferred,
	count: int,
	paused: bool,
	interleaved: bool,
	action: Input,
}

names := [2]string{"alpha", "beta"}
runs, serial, remaining: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(row: q.Record, key: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(row, key), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Input, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "alias", "gen", "scope", "cut"}) or_return
	op := q.expect_string(q.field_value(r, "op")) or_return
	for label, candidate in OPERATIONS {
		if label == op {act.op = candidate}
	}
	act.alias = num(r, "alias") or_return
	act.gen = num(r, "gen") or_return
	act.scope = num(r, "scope") or_return
	act.cut = num(r, "cut") or_return
	if act.op == .Invalid || act.alias > 1 || act.scope > 1 || act.cut > 4 {return {}, bad("invalid source action")}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (expected: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "observed")) or_return
	q.require_exact_fields(r, {"catalogue", "status", "gen", "ids"}) or_return
	cat := q.expect_list(q.field_value(r, "catalogue")) or_return
	if len(cat) != 2 {return {}, bad("expected two aliases")}
	for item, i in cat {
		b := q.expect_record(item) or_return
		q.require_exact_fields(b, {"gen", "state", "scope"}) or_return
		expected.catalogue[i].gen = num(b, "gen") or_return
		expected.catalogue[i].scope = num(b, "scope") or_return
		state := q.expect_string(q.field_value(b, "state")) or_return
		expected.catalogue[i].state = binding_state(state)
		if expected.catalogue[i].state == .Invalid || expected.catalogue[i].scope > 1 {
			return {}, bad("invalid source binding")
		}
	}
	status := q.expect_string(q.field_value(r, "status")) or_return
	for label, candidate in STATUSES {
		if label == status {expected.status = candidate}
	}
	if expected.status == .Invalid {return {}, bad("invalid expected status")}
	expected.gen = num(r, "gen") or_return
	ids := q.expect_list(q.field_value(r, "ids")) or_return
	if len(ids) > len(expected.ids) {return {}, bad("too many expected IDs")}
	expected.count = len(ids)
	for item, i in ids {expected.ids[i] = q.expect_int(item, u64) or_return}
	return expected, nil
}

binding_state :: proc(text: string) -> Binding_State {
	for label, candidate in BINDINGS {
		if label == text {return candidate}
	}
	return .Invalid
}

// Commands and their streams live within one step, including all callbacks.
join :: proc(parts: ..[]string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for part in parts {append(&out, ..part)}
	return out[:]
}

new_file :: proc(s: ^Replay, data: string) -> i32 {
	serial += 1
	path := fmt.ctprintf("%s.io.%d", s.path, serial)
	fd := i32(posix.open(path, {.CREAT, .EXCL, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd >= 0 && !cli.write_all(fd, transmute([]u8)data) {
		posix.close(posix.FD(fd))
		return -1
	}
	return fd
}

read_bytes :: proc(fd: i32, a: mem.Allocator) -> (string, bool) {
	size := posix.lseek(posix.FD(fd), 0, .END)
	if size < 0 || size > 1 << 20 || posix.lseek(posix.FD(fd), 0, .SET) < 0 {return "", false}
	buf, err := make([]u8, int(size), a)
	if err != .None {return "", false}
	at := 0
	for at < len(buf) {
		chunk_size: int = len(buf) - at
		count := posix.read(posix.FD(fd), raw_data(buf[at:]), uint(chunk_size))
		if count <= 0 {
			delete(buf, a)
			return "", false
		}
		at += int(count)
	}
	return string(buf), true
}

field :: proc(body, key: string) -> string {
	marker := fmt.tprintf(`"%s":"`, key)
	start := strings.index(body, marker)
	if start < 0 {return ""}
	value := body[start + len(marker):]
	end := strings.index_byte(value, '"')
	return value[:end] if end >= 0 else ""
}

call :: proc(s: ^Replay, argv: []string, stdin := "", hook: ^cli.Source_Replay_Hook = nil) -> (status, output: string) {
	in_fd := new_file(s, stdin)
	if in_fd < 0 {return "fixture-stdin", ""}
	defer posix.close(posix.FD(in_fd))
	out_fd := new_file(s, "")
	if out_fd < 0 {return "fixture-stdout", ""}
	defer posix.close(posix.FD(out_fd))
	err_fd := new_file(s, "")
	if err_fd < 0 {return "fixture-stderr", ""}
	defer posix.close(posix.FD(err_fd))
	if posix.lseek(posix.FD(in_fd), 0, .SET) < 0 {return "fixture-seek", ""}
	streams := cli.Streams{in_fd, out_fd, err_fd}
	code := cli.run_with_source_hook(argv, streams, context.allocator, hook) if hook != nil else
		cli.run(argv, streams, context.allocator)
	out, ok_out := read_bytes(out_fd, context.temp_allocator)
	err, ok_err := read_bytes(err_fd, context.temp_allocator)
	if !ok_out || !ok_err {return "fixture-read", ""}
	if code == 0 && err == "" {return "ok", out}
	if code == 1 && out == "" {return field(err, "reason"), ""}
	return fmt.tprintf("unexpected-streams-%d", code), out
}

note_image :: proc(s: ^Replay, a: mem.Allocator) -> (string, bool) {
	fd := i32(posix.open(fmt.ctprintf("%s/knowledge.img", s.path), {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return "", false}
	defer posix.close(posix.FD(fd))
	return read_bytes(fd, a)
}

scope :: proc(index: u64) -> []string {
	if index == 1 {return join([]string{"--library", "lib", "--notebook", "book", "--topic", "east"})}
	return join([]string{"--library", "lib", "--notebook", "book", "--topicless"})
}

scope_consent :: proc(index: u64) -> []string {
	if index == 1 {return join([]string{"lib", "book", "topic", "east"})}
	return join([]string{"lib", "book", "topicless"})
}

base :: proc(s: ^Replay) -> []string {
	return join([]string{"--store", s.path, "--output", "json"})
}

boundary :: proc(data: rawptr, at: cli.Source_Replay_Boundary) -> bool {
	return at != (^cli.Source_Replay_Boundary)(data)^
}

execute :: proc(s: ^Replay, input: Input) -> (string, string) {
	name, gen := names[input.alias], fmt.tprintf("%d", input.gen)
	switch input.op {
	case .List, .Find, .Begin:
		verb := "find" if input.op == .Find else "list"
		tail: []string
		if input.op == .Find {tail = []string{"--title", "東京検索"}}
		argv := join([]string{verb}, base(s), []string{"--source", name, "--generation", gen}, tail)
		hook := cli.Source_Replay_Hook{s, replay_interleaving}
		if input.op == .Begin {return call(s, argv, "", &hook)}
		return call(s, argv)
	case .Test:
		return call(s, join([]string{"source", "test", name}, base(s), []string{"--generation", gen}))
	case .Create, .Rotate, .Revoke:
		op := OPERATIONS[input.op]
		selector, confirmation: []string
		if input.op != .Revoke {selector, confirmation = scope(input.scope), scope_consent(input.scope)}
		argv := join([]string{"source", op, name}, base(s), selector,
			[]string{"--generation", gen, "--actor", "user", "--confirm", op, "user", name, gen}, confirmation)
		cut := [5]cli.Source_Replay_Boundary{.Stage_Created, .Before_Rename, .After_Rename, .Final_Sync, .Acknowledgement}
		hook := cli.Source_Replay_Hook{&cut[input.cut], boundary}
		if input.cut != 0 {return call(s, argv, "", &hook)}
		return call(s, argv)
	case .Reopen:
		return call(s, join([]string{"source", "list"}, base(s)))
	case .Invalid, .Init, .Finish: return "invalid-replay-action", ""
	}
	return "invalid-replay-action", ""
}

apply_init :: proc(s: ^Replay, act: Input) -> bool {
	if act.op != .Init {return false}
	scratch := replay_base()
	if scratch == nil {return false}
	runs += 1
	path := fmt.aprintf("%s/source-replay.%d.%d", string(scratch), posix.getpid(), runs)
	s.path = path
	if posix.mkdir(fmt.ctprintf("%s", path), transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	for i in 0 ..< 2 {
		id, ver := fmt.tprintf("%d", 7 + i), fmt.tprintf("%d", i)
		status, _ := call(s, join([]string{"create", id}, base(s), scope(u64(i)),
			[]string{"--stdin", "--actor", "user", "--version", ver, "--revision", "0", "--confirm", "create", "user", id},
			scope_consent(u64(i)), []string{ver, "0"}), "# 東京検索\nprivate note\n")
		if status != "ok" {return false}
	}
	var_image, ok := note_image(s, context.allocator)
	s.image, s.status = var_image, "ok"
	return ok
}

apply_step :: proc(s: ^Replay, act: Input) -> bool {
	s.action, s.output, s.status = act, "", ""
	#partial switch act.op {
	case .Begin:
		if s.pending.op != .Invalid {return false}
		s.pending, s.status = act, "pending"
	case .Finish:
		if s.pending.op != .Begin {return false}
		s.paused, s.interleaved = false, true
		s.status, s.output = execute(s, s.pending)
		s.pending, s.count = {}, 0
	case:
		if s.pending.op == .Invalid {
			s.status, s.output = execute(s, act)
		}
	}
	return true
}

observe :: proc(s: ^Replay, expected: Expected, status, output: string, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", STATUSES[expected.status], status)
	receipt := output
	if at := strings.index(receipt, `,"sources":`); at >= 0 {receipt = receipt[:at]}
	gen_text := field(receipt, "generation")
	gen, valid := cli.parse_u64(gen_text)
	ok = q.check_field(diffs, "generation", expected.gen, gen) && ok
	ok = q.check_field(diffs, "generation rendered", expected.gen != 0, valid) && ok
	rest := output
	got := make([dynamic]u64, context.temp_allocator)
	for {
		start := strings.index(rest, `"id":"`)
		if start < 0 {break}
		rest = rest[start + 6:]
		end := strings.index_byte(rest, '"')
		if end < 0 {break}
		id, _ := cli.parse_u64(rest[:end])
		append(&got, id)
		rest = rest[end + 1:]
	}
	ids := expected.ids
	ok = q.check_list(diffs, "ids", ids[:expected.count], got[:]) && ok
	bytes, read := note_image(s, context.temp_allocator)
	ok = q.check_field(diffs, "note bytes unchanged", true, read && s.image == bytes) && ok
	for name, i in names {
		want := expected.catalogue[i]
		state, meta := call(s, join([]string{"source", "inspect", name}, base(s)))
		if state == "source-missing" {
			ok = q.check_field(diffs, name, want, Binding{}) && ok
			continue
		}
		seen := binding_state(field(meta, "state"))
		generation, present := cli.parse_u64(field(meta, "generation"))
		found := Binding{gen = generation, state = seen}
		if field(meta, "topic") == "east" {found.scope = 1}
		scope_ok := false
		if seen == .Live {
			scope_ok = field(meta, "library") == "lib" && field(meta, "notebook") == "book" &&
				(found.scope == 1 || strings.contains(meta, `"topicless":true`))
		} else if seen == .Revoked {
			scope_ok = !strings.contains(meta, `"topic`) && field(meta, "library") == "" && field(meta, "notebook") == ""
		}
		ok = q.check_field(diffs, name, want, found) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s inspect envelope", name), true,
			state == "ok" && field(meta, "name") == name && present && scope_ok) && ok
	}
	return ok
}

replay_interleaving :: proc(data: rawptr, at: cli.Source_Replay_Boundary) -> bool {
	if at != .After_Scan {return true}
	s := (^Replay)(data)
	if s.paused {return false}
	s.paused = true
	for item in s.queued[:s.count] {
		status, out := execute(s, item.input)
		diffs := make([dynamic]q.Field_Diff, context.temp_allocator)
		if !observe(s, item.expected, status, out, &diffs) {
			for diff in diffs {
				fmt.eprintfln("intervening %s field %s: expected %s actual %s",
					OPERATIONS[item.input.op], diff.field, diff.expected, diff.actual)
			}
			s.interleaved = false
			return false
		}
	}
	return true
}

compare :: proc(s: ^Replay, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	if s.pending.op == .Begin && s.action.op != .Begin {
		if s.count >= len(s.queued) {return false}
		s.queued[s.count] = Deferred{s.action, expected}
		s.count += 1
		return true
	}
	ok := observe(s, expected, s.status, s.output, diffs)
	if s.action.op == .Finish {
		ok = q.check_field(diffs, "read reached post-scan pause", true, s.paused) && ok
		ok = q.check_field(diffs, "intervening observations", true, s.interleaved) && ok
	}
	return ok
}

cleanup :: proc(s: ^Replay) {
	if s.pending.op != .Invalid {remaining += 1}
	delete(s.image)
	delete(s.path)
}

action_name :: proc(a: Input) -> string {return OPERATIONS[a.op]}

crash_at_boundary :: proc(data: rawptr, at: cli.Source_Replay_Boundary) -> bool {
	if at == (^cli.Source_Replay_Boundary)(data)^ {os.exit(83)}
	return true
}

main :: proc() {
	args := os.args[1:]
	if len(args) >= 2 && args[0] == "--crash-source" {
		at: cli.Source_Replay_Boundary
		switch args[1] {
		case "before-rename": at = .Before_Rename
		case "after-rename": at = .After_Rename
		case: os.exit(2)
		}
		hook := cli.Source_Replay_Hook{&at, crash_at_boundary}
		os.exit(cli.run_with_source_hook(args[2:], cli.Streams{0, 1, 2}, context.allocator, &hook))
	}
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay, Expected, Input){
		name = "knowledgecli sources",
		decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		cleanup = cleanup, action_name = action_name,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if remaining != 0 {
		fmt.eprintln("trace ended before the pending read finished")
		return 1
	}
	return 0
}
