#+test
#+build darwin
package hookcli

// Real descriptor, mode, lock and fault cases over synthetic roots. The gate
// names a private empty directory with HOOK_TEST_ROOT.

import agenthook "../agenthook"
import pdfcli "../pdfcli"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

HOOK_TEST_ROOT :: #config(HOOK_TEST_ROOT, "")

@(private = "file")
LINE :: "{\"n\":1}\n"

@(private = "file")
dir_mode :: proc(path: cstring, mode: u16) -> bool {
	return posix.chmod(path, transmute(posix.mode_t)mode) == .OK
}

@(private = "file")
fixture :: proc(t: ^testing.T, name: string) -> (root: string, ok: bool) {
	if !testing.expect(t, HOOK_TEST_ROOT != "", "HOOK_TEST_ROOT is required") {
		return "", false
	}
	root = fmt.tprintf("%s/%s", HOOK_TEST_ROOT, name)
	path := fmt.ctprintf("%s", root)
	made := posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK && dir_mode(path, 0o700)
	return root, testing.expect(t, made)
}

@(private = "file")
journal_path :: proc(root: string) -> cstring {
	return fmt.ctprintf("%s/hooks/captures.jsonl", root)
}

@(private = "file")
contents :: proc(path: cstring, buf: []u8) -> string {
	fd := hk_openat(AT_FDCWD, path, O_RDONLY)
	if fd < 0 {
		return "<absent>"
	}
	defer posix.close(posix.FD(fd))
	n := int(posix.read(posix.FD(fd), raw_data(buf), c.size_t(uint(len(buf)))))
	return string(buf[:max(n, 0)])
}

// Sets the file length, ending in `tail`.
@(private = "file")
reshape :: proc(path: cstring, size: int, tail: u8) -> bool {
	fd := hk_openat(AT_FDCWD, path, O_RDWR)
	if fd < 0 {
		return false
	}
	defer posix.close(posix.FD(fd))
	byte_value := [1]u8{tail}
	if posix.ftruncate(posix.FD(fd), posix.off_t(size - 1)) != .OK {
		return false
	}
	if posix.lseek(posix.FD(fd), posix.off_t(size - 1), .SET) < 0 {
		return false
	}
	return posix.write(posix.FD(fd), raw_data(byte_value[:]), c.size_t(1)) == 1
}

@(private = "file")
size_of_file :: proc(path: cstring) -> int {
	fd := hk_openat(AT_FDCWD, path, O_RDONLY)
	if fd < 0 {
		return -1
	}
	defer posix.close(posix.FD(fd))
	size, ok := journal_size(fd)
	return int(size) if ok else -1
}

@(private = "file")
append_text :: proc(root: string, text: string, faults := Faults{}) -> agenthook.Sink_Result {
	return append_with(root, transmute([]u8)text, faults)
}

@(test)
argument_forms_are_exact :: proc(t: ^testing.T) {
	args, usage := parse_args([]string{"claude-code"})
	testing.expect(t, usage == .None && args.vendor == .Claude && args.source == .Stdin)
	args, usage = parse_args([]string{"codex", "-"})
	testing.expect(t, usage == .None && args.source == .File && args.file == "-")
	args, usage = parse_args([]string{"cursor", "--dry-run"})
	testing.expect(t, usage == .None && args.source == .Dry_Run)
	_, usage = parse_args([]string{})
	testing.expect_value(t, usage, Usage.Missing_Vendor)
	_, usage = parse_args([]string{"--dry-run", "codex"})
	testing.expect_value(t, usage, Usage.Missing_Vendor)
	_, usage = parse_args([]string{"Claude"})
	testing.expect_value(t, usage, Usage.Unknown_Vendor)
	bad := [][]string {
		{"codex", "--"}, {"codex", "-x"}, {"codex", "--dry-run="}, {"codex", "--dry-run=1"},
		{"codex", "--other"}, {"codex", "--dry-run", "--dry-run"}, {"codex", "a", "b"},
		{"codex", "a", "--dry-run"}, {"codex", "--dry-run", "a"},
	}
	for tail in bad {
		_, usage = parse_args(tail)
		testing.expectf(t, usage == .Invalid_Arguments, "%v gave %v", tail, usage)
	}
}

@(test)
rendered_result_and_line_are_exact_and_redacted :: proc(t: ^testing.T) {
	payload := `{"session_id":"SENTINEL-S","hook_event_name":"SENTINEL-E","cwd":"SENTINEL-C","SENTINEL-K":["SENTINEL-V"]}`
	env := agenthook.Env {
		workflow        = "SENTINEL-W",
		execution       = "SENTINEL-X",
		node            = "SENTINEL-N",
		node_execution  = "SENTINEL-Y",
		manager_session = "SENTINEL-M",
	}
	d := agenthook.decide(.Cursor, .File, true, transmute([]u8)payload, env)
	line, result: pdfcli.Writer
	testing.expect(t, pdfcli.writer_init(&line, agenthook.MAX_LINE_BYTES, context.allocator))
	defer pdfcli.writer_destroy(&line)
	testing.expect(t, pdfcli.writer_init(&result, MAX_RESULT_BYTES, context.allocator))
	defer pdfcli.writer_destroy(&result)
	render_line(&line, d.receipt)
	render_result(&result, Args{vendor = .Cursor, source = .File, file = "SENTINEL-F"}, agenthook.settle(d, .Confirmed))
	testing.expect_value(t, string(line.buf[:]), `{"context":{"agent_backend":null,"manager_session_id":"[REDACTED]","node_execution_id":"[REDACTED]","node_id":"[REDACTED]","workflow_execution_id":"[REDACTED]","workflow_id":"[REDACTED]"},"event":"[REDACTED]","payload":{"hook_event_name":"[REDACTED]","session_id":"[REDACTED]"},"session_id":"[REDACTED]","vendor":"cursor"}` + "\n")
	testing.expect_value(t, string(result.buf[:]), `{"command":"cursor","records":["vendor=cursor","event=[REDACTED]","agentSessionId=[REDACTED]"],"scope":"hook","status":"ok","target":"[REDACTED]"}` + "\n")
	testing.expect(t, !strings.contains(string(line.buf[:]), "SENTINEL"))
	testing.expect(t, !strings.contains(string(result.buf[:]), "SENTINEL"))
	// The detector must reject a contaminated text.
	testing.expect(t, strings.contains(payload, "SENTINEL"))
}

@(test)
append_creates_private_objects_and_keeps_earlier_bytes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "append") or_else ""
	if root == "" {
		return
	}
	buf: [256]u8
	testing.expect_value(t, append_capture(root, transmute([]u8)string(LINE)), agenthook.Sink_Result.Confirmed)
	testing.expect_value(t, append_text(root, "{\"n\":2}\n"), agenthook.Sink_Result.Confirmed)
	testing.expect_value(t, contents(journal_path(root), buf[:]), "{\"n\":1}\n{\"n\":2}\n")
	st: posix.stat_t
	testing.expect(t, posix.fstatat(posix.FD(AT_FDCWD), fmt.ctprintf("%s/hooks", root), &st, {.SYMLINK_NOFOLLOW}) == .OK)
	testing.expect_value(t, (transmute(u16)st.st_mode) & 0o7777, u16(0o700))
	testing.expect(t, posix.fstatat(posix.FD(AT_FDCWD), journal_path(root), &st, {.SYMLINK_NOFOLLOW}) == .OK)
	testing.expect_value(t, (transmute(u16)st.st_mode) & 0o7777, u16(0o600))
}

@(test)
unsafe_objects_are_refused_without_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "unsafe") or_else ""
	if root == "" {
		return
	}
	for bad in ([]string{"", "relative", fmt.tprintf("%s/", root), fmt.tprintf("%s/../unsafe", root), fmt.tprintf("%s/missing", root)}) {
		testing.expectf(t, append_text(bad, LINE) == .Refused, "%q must be refused", bad)
	}
	path := fmt.ctprintf("%s", root)
	for mode in ([]u16{0o755, 0o750, 0o1700}) {
		testing.expect(t, dir_mode(path, mode))
		testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	}
	testing.expect(t, dir_mode(path, 0o700))
	link := fmt.tprintf("%s-link", root)
	testing.expect(t, posix.symlink(path, fmt.ctprintf("%s", link)) == .OK)
	testing.expect_value(t, append_text(link, LINE), agenthook.Sink_Result.Refused)
	buf: [64]u8
	testing.expect_value(t, contents(journal_path(root), buf[:]), "<absent>")
	testing.expect_value(t, append_text(root, "no newline"), agenthook.Sink_Result.Refused)
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	for mode in ([]u16{0o644, 0o400, 0o4600}) {
		testing.expect(t, dir_mode(journal_path(root), mode))
		testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	}
	testing.expect(t, dir_mode(journal_path(root), 0o600))
	testing.expect_value(t, contents(journal_path(root), buf[:]), LINE)
}

@(test)
torn_tail_and_capacity_edges_are_refused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "edges") or_else ""
	if root == "" {
		return
	}
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	path := journal_path(root)
	testing.expect(t, reshape(path, 8, 'x'))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	testing.expect_value(t, size_of_file(path), 8)
	limit := int(agenthook.MAX_JOURNAL_BYTES)
	testing.expect(t, reshape(path, limit - len(LINE) + 1, '\n'))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	testing.expect(t, reshape(path, limit - len(LINE), '\n'))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	testing.expect_value(t, size_of_file(path), limit)
	testing.expect_value(t, append_text(root, "\n"), agenthook.Sink_Result.Refused)
}

@(test)
held_lock_times_out_then_releases :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "lock") or_else ""
	if root == "" {
		return
	}
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	holder := hk_openat(AT_FDCWD, journal_path(root), O_RDWR)
	testing.expect(t, holder >= 0 && hk_flock(holder, LOCK_EX | LOCK_NB) == 0)
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	testing.expect_value(t, size_of_file(journal_path(root)), len(LINE))
	posix.close(posix.FD(holder))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	testing.expect_value(t, size_of_file(journal_path(root)), 2 * len(LINE))
}

@(test)
faults_restore_or_report_uncertainty :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "faults") or_else ""
	if root == "" {
		return
	}
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	buf: [256]u8
	path := journal_path(root)
	for faults in ([]Faults{{cut_write = 3}, {fail_sync = true}}) {
		testing.expect_value(t, append_text(root, LINE, faults), agenthook.Sink_Result.Refused)
		testing.expect_value(t, contents(path, buf[:]), LINE)
	}
	testing.expect_value(t, append_text(root, LINE, Faults{fail_dir_sync = true}), agenthook.Sink_Result.Uncertain)
	testing.expect_value(t, contents(path, buf[:]), LINE)
	testing.expect_value(t, append_text(root, LINE, Faults{cut_write = 3, fail_restore = true}), agenthook.Sink_Result.Uncertain)
	testing.expect_value(t, size_of_file(path), len(LINE) + 3)
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	testing.expect(t, reshape(path, len(LINE), '\n'))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
}

@(private = "file")
failing_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// The lowest free descriptor number. A leaked descriptor raises it.
@(private = "file")
next_fd :: proc() -> i32 {
	fd := hk_openat(AT_FDCWD, "/", O_RDONLY)
	posix.close(posix.FD(fd))
	return fd
}

@(test)
descriptors_are_released_on_every_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "descriptors") or_else ""
	if root == "" {
		return
	}
	lowest := next_fd()
	testing.expect(t, lowest >= 0)
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	testing.expect_value(t, next_fd(), lowest)
	for faults in ([]Faults{{cut_write = 3}, {fail_sync = true}, {fail_dir_sync = true}}) {
		testing.expect(t, append_text(root, LINE, faults) != .Confirmed)
		testing.expect_value(t, next_fd(), lowest)
	}
	testing.expect_value(t, append_text(fmt.tprintf("%s/missing", root), LINE), agenthook.Sink_Result.Refused)
	testing.expect_value(t, next_fd(), lowest)
	testing.expect(t, dir_mode(journal_path(root), 0o644))
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Refused)
	testing.expect_value(t, next_fd(), lowest)
	testing.expect_value(t, open_input(root), i32(-1))
	testing.expect_value(t, next_fd(), lowest)
}

// The comparison made under the lock between a held object and its name.
@(test)
swapped_journal_entry_is_detected :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := fixture(t, "swapped") or_else ""
	if root == "" {
		return
	}
	testing.expect_value(t, append_text(root, LINE), agenthook.Sink_Result.Confirmed)
	root_fd := open_root(root)
	if !testing.expect(t, root_fd >= 0) {
		return
	}
	defer posix.close(posix.FD(root_fd))
	hooks := open_hooks(root_fd)
	if !testing.expect(t, hooks >= 0) {
		return
	}
	defer posix.close(posix.FD(hooks))
	held := open_journal(hooks)
	if !testing.expect(t, held >= 0) {
		return
	}
	defer posix.close(posix.FD(held))
	testing.expect(t, same_entry(hooks, "captures.jsonl", held))
	testing.expect(t, posix.unlink(journal_path(root)) == .OK)
	testing.expect(t, !same_entry(hooks, "captures.jsonl", held))
	other := open_journal(hooks)
	if !testing.expect(t, other >= 0) {
		return
	}
	defer posix.close(posix.FD(other))
	testing.expect(t, !same_entry(hooks, "captures.jsonl", held))
	testing.expect(t, same_entry(hooks, "captures.jsonl", other))
}

// The input buffer cannot be allocated, so nothing is read or stored.
@(test)
allocation_failure_is_an_input_error :: proc(t: ^testing.T) {
	failing := mem.Allocator{procedure = failing_allocator_proc}
	testing.expect_value(t, run([]string{"codex"}, failing), 1)
	testing.expect_value(t, record(agenthook.Receipt{}, failing), agenthook.Sink_Result.Refused)
}
