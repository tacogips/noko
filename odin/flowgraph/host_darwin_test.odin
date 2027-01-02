#+build darwin
#+test
package flowgraph

import "core:c"
import "core:mem"
import "core:strings"
import "core:testing"

// The snapshot's descriptor calls, the close before hand-off, the bounded
// retries and the signal installation, on scripted calls. No file is opened.

@(private = "file")
IO_LINE :: "noko: workflow: io\n"

@(private = "file")
PLAIN :: `{"id":"w","nodes":[{"id":"A"}]}`

// A per-call file and writer. The first member is read by the Host procedures.
@(private = "file")
Script :: struct {
	// lifetime: borrows the source of the test.
	data:                                        string,
	offset:                                      int,
	// Interruptions each call answers before it succeeds.
	open_eintr, stat_eintr, statfs_eintr:        int,
	// Read interruptions before the first byte and again before the second
	// half. A nonzero `short` makes the first read return that many bytes.
	read_eintr, second_eintr, short:             int,
	close_err:                                   c.int,
	stat_mode:                                   u64,
	opens, stats, statfses, reads, closes:       int,
	strict_opens, writes, installs:              int,
	install_result:                              c.int,
	out, err:                                    strings.Builder,
}

@(private = "file")
script :: proc(data: string) -> Script {
	return {data = data, stat_mode = u64(S_IFREG), out = strings.builder_make(context.temp_allocator), err = strings.builder_make(context.temp_allocator)}
}

@(private = "file")
script_open :: proc(user: rawptr, path: cstring, flags: c.int) -> (c.int, c.int) {
	s := (^Script)(user)
	s.opens += 1
	if flags & O_NOFOLLOW != 0 { s.strict_opens += 1 }
	if s.open_eintr > 0 {
		s.open_eintr -= 1
		return -1, EINTR
	}
	return 7, 0
}

@(private = "file")
script_stat :: proc(user: rawptr, fd: c.int, st: ^Stat_Words) -> c.int {
	s := (^Script)(user)
	s.stats += 1
	if s.stat_eintr > 0 {
		s.stat_eintr -= 1
		return EINTR
	}
	st[0] = s.stat_mode << 32
	return 0
}

@(private = "file")
script_statfs :: proc(user: rawptr, fd: c.int, fs: ^Statfs_Words) -> c.int {
	s := (^Script)(user)
	s.statfses += 1
	if s.statfs_eintr > 0 {
		s.statfs_eintr -= 1
		return EINTR
	}
	fs[8] = u64(MNT_LOCAL)
	return 0
}

@(private = "file")
script_read :: proc(user: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
	s := (^Script)(user)
	s.reads += 1
	if s.offset == 0 && s.read_eintr > 0 {
		s.read_eintr -= 1
		return -1, EINTR
	}
	if s.offset > 0 && s.second_eintr > 0 {
		s.second_eintr -= 1
		return -1, EINTR
	}
	n := len(s.data) - s.offset
	if s.short > 0 && s.offset == 0 { n = min(n, s.short) }
	n = copy(dst, s.data[s.offset:s.offset + n])
	s.offset += n
	return n, 0
}

@(private = "file")
script_close :: proc(user: rawptr, fd: c.int) -> c.int {
	s := (^Script)(user)
	s.closes += 1
	return s.close_err
}

@(private = "file")
script_calls :: proc(s: ^Script) -> File_Calls {
	return {user = s, open = script_open, stat = script_stat, statfs = script_statfs, read = script_read, close = script_close}
}

@(private = "file")
script_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return snapshot_with(script_calls((^Script)(ctx)), path, a, false)
}

@(private = "file")
script_snapshot_strict :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return snapshot_with(script_calls((^Script)(ctx)), path, a, true)
}

@(private = "file")
script_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^Script)(ctx)
	s.writes += 1
	strings.write_string(&s.err if stream == .Err else &s.out, data)
	return true
}

@(private = "file")
script_host :: proc(s: ^Script) -> Host {
	return {ctx = s, snapshot = script_snapshot, snapshot_strict = script_snapshot_strict, write = script_write}
}

// Runs the command on a tracked allocator: every byte it took is returned.
@(private = "file")
run_tracked :: proc(t: ^testing.T, s: ^Script, tail: []string, loc := #caller_location) -> int {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	code := execute(script_host(s), tail, mem.tracking_allocator(&track))
	testing.expect_value(t, len(track.allocation_map), 0, loc = loc)
	testing.expect_value(t, len(track.bad_free_array), 0, loc = loc)
	return code
}

// The snapshot as a value: released at once, its status and bytes checked.
@(private = "file")
expect_snapshot :: proc(t: ^testing.T, s: ^Script, strict: bool, want: Snapshot_Status, loc := #caller_location) {
	snap := snapshot_with(script_calls(s), "f", context.allocator, strict)
	defer release_snapshot(snap, context.allocator)
	testing.expect_value(t, snap.status, want, loc = loc)
	if want == .Ok {
		testing.expect_value(t, string(snap.bytes), s.data, loc = loc)
		testing.expect_value(t, len(snap.backing), MAX_INPUT_BYTES + 1, loc = loc)
	} else {
		testing.expect(t, snap.bytes == nil && snap.backing == nil, loc = loc)
	}
}

@(test)
test_snapshot_close_failure_withholds_the_bytes :: proc(t: ^testing.T) {
	for strict in ([2]bool{false, true}) {
		data := VERSIONED_FANOUT if strict else PLAIN
		tail := []string{"inspect", "--file", "f"} if strict else []string{"inspect", "f"}
		clean := script(data)
		testing.expect_value(t, run_tracked(t, &clean, tail), 0)
		testing.expect(t, len(strings.to_string(clean.out)) > 0)
		testing.expect_value(t, clean.closes, 1)

		s := script(data)
		s.close_err = 9
		testing.expect_value(t, run_tracked(t, &s, tail), 1)
		testing.expect_value(t, strings.to_string(s.out), "")
		testing.expect_value(t, strings.to_string(s.err), IO_LINE)
		testing.expect_value(t, s.closes, 1)
		// Interrupted close is not retried.
		s = script(data)
		s.close_err = EINTR
		testing.expect_value(t, run_tracked(t, &s, tail), 1)
		testing.expect_value(t, s.closes, 1)
	}
	// An earlier failure is kept when the close fails too.
	big := strings.repeat("x", MAX_INPUT_BYTES + 1, context.allocator)
	defer delete(big)
	over := script(big)
	over.close_err = 9
	expect_snapshot(t, &over, false, .Limit)
	testing.expect_value(t, over.closes, 1)

	// Not a regular file: refused before any read, one close.
	dir := script(PLAIN)
	dir.stat_mode = 0o040000
	expect_snapshot(t, &dir, false, .Io)
	testing.expect_value(t, dir.reads, 0)
	testing.expect_value(t, dir.closes, 1)

	// The buffer cannot be had: one close, nothing read.
	none := script(PLAIN)
	fail := Fail_Alloc{fail_at = 0, backing = context.allocator}
	snap := snapshot_with(script_calls(&none), "f", {procedure = fail_alloc_proc, data = &fail}, false)
	testing.expect_value(t, snap.status, Snapshot_Status.Out_Of_Memory)
	testing.expect_value(t, none.reads, 0)
	testing.expect_value(t, none.closes, 1)
}

@(test)
test_snapshot_interruptions_are_bounded :: proc(t: ^testing.T) {
	// Operations: open, fstat, fstatfs, read. Sixteen interruptions in a row
	// refuse; fifteen then success reads the input.
	for op in 0 ..< 4 {
		for interrupts in ([]int{HOST_TRIES - 1, HOST_TRIES}) {
			s := script(PLAIN)
			switch op {
			case 0: s.open_eintr = interrupts
			case 1: s.stat_eintr = interrupts
			case 2: s.statfs_eintr = interrupts
			case 3: s.read_eintr = interrupts
			}
			failed := interrupts == HOST_TRIES
			expect_snapshot(t, &s, true, .Io if failed else .Ok)
			calls := ([4]int{s.opens, s.stats, s.statfses, s.reads})[op]
			// A success adds its own call, and the read its end of file.
			want := HOST_TRIES if failed else interrupts + 1 + (1 if op == 3 else 0)
			testing.expect_value(t, calls, want)
			testing.expect_value(t, s.closes, 0 if failed && op == 0 else 1)
			if failed && op < 3 { testing.expect_value(t, s.reads, 0) }
		}
	}
	// Bytes reset the count: two bursts around a short read.
	s := script(PLAIN)
	s.read_eintr, s.short, s.second_eintr = HOST_TRIES - 1, 4, HOST_TRIES - 1
	expect_snapshot(t, &s, false, .Ok)
	testing.expect_value(t, s.reads, 2 * (HOST_TRIES - 1) + 3)
	testing.expect_value(t, s.strict_opens, 0)

	// A burst after a prefix that never ends refuses and releases the prefix.
	s = script(PLAIN)
	s.short, s.second_eintr = 4, HOST_TRIES
	expect_snapshot(t, &s, false, .Io)
	testing.expect_value(t, s.reads, 1 + HOST_TRIES)
	testing.expect_value(t, s.closes, 1)
}

@(private = "file")
script_install :: proc(user: rawptr, sig: c.int, act: ^Sigaction) -> c.int {
	s := (^Script)(user)
	s.installs += 1
	if sig != SIGPIPE || act.handler != SIG_IGN { return -1 }
	return s.install_result
}

@(test)
test_refused_signal_installation_has_no_effect :: proc(t: ^testing.T) {
	for tail in ([][]string{{"--help"}, {"inspect", "f"}}) {
		s := script(PLAIN)
		s.install_result = -1
		testing.expect_value(t, process_with({user = &s, install = script_install}, script_host(&s), tail, context.allocator), 1)
		testing.expect_value(t, s.installs, 1)
		testing.expect_value(t, s.opens + s.reads + s.writes, 0)

		s = script(PLAIN)
		testing.expect_value(t, process_with({user = &s, install = script_install}, script_host(&s), tail, context.allocator), 0)
		testing.expect_value(t, s.installs, 1)
		testing.expect_value(t, s.writes, 1)
		testing.expect_value(t, s.opens, 0 if tail[0] == "--help" else 1)
	}
}
