package flowgraph

import "core:mem"

// The only effect sequence: route argv, read one snapshot, build the whole
// result, write it. All effects go through Host so tests can inject read,
// allocation and write failures. Nothing from argv, the path, the file or the
// OS reaches a diagnostic: failures print only `noko: workflow: CODE`.

Stream :: enum u8 {
	Out,
	Err,
}

Snapshot_Status :: enum u8 {
	Ok,
	Io,
	Limit,
	Out_Of_Memory,
}

// `bytes` is the input. `backing` is the exact allocation to release (nil
// when `bytes` is not owned). Both are valid only until release_snapshot.
Snapshot :: struct {
	status:  Snapshot_Status,
	bytes:   []u8,
	backing: []u8,
}

Host :: struct {
	ctx:      rawptr,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot,
	write:    proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
}

Route :: enum u8 {
	Usage,
	Help,
	Inspect,
}

// Match the borrowed tail (argv after `workflow`) literally.
route :: proc(tail: []string) -> (r: Route, path: string) {
	switch len(tail) {
	case 1:
		if tail[0] == "--help" { return .Help, "" }
	case 2:
		if tail[0] == "inspect" && valid_path_arg(tail[1]) { return .Inspect, tail[1] }
	}
	return .Usage, ""
}

// One nonempty path without NUL or leading dash.
valid_path_arg :: proc "contextless" (p: string) -> bool {
	if len(p) == 0 || p[0] == '-' { return false }
	for i in 0 ..< len(p) {
		if p[i] == 0 { return false }
	}
	return true
}

@(private)
release_snapshot :: proc(s: Snapshot, a: mem.Allocator) {
	if s.backing != nil { delete(s.backing, a) }
}

// Write the one-line failure and return the exit code. A failing stderr is
// ignored: there is nowhere left to report it.
@(private)
fail :: proc(h: Host, c: Code) -> int {
	buf: [64]u8
	w := Writer{buf = buf[:]}
	put_str(&w, "noko: workflow: ")
	put_str(&w, code_text(c))
	put_str(&w, "\n")
	_ = h.write(h.ctx, .Err, string(w.buf[:w.n]))
	return exit_code(c)
}

execute :: proc(h: Host, tail: []string, a: mem.Allocator) -> int {
	r, path := route(tail)
	switch r {
	case .Usage:
		return fail(h, .Usage)
	case .Help:
		if !h.write(h.ctx, .Out, HELP_TEXT) { return fail(h, .Write_Failed) }
		return 0
	case .Inspect:
	}
	if len(path) > MAX_PATH_BYTES { return fail(h, .Io) }
	snap := h.snapshot(h.ctx, path, a)
	defer release_snapshot(snap, a)
	switch snap.status {
	case .Ok:
	case .Io:            return fail(h, .Io)
	case .Limit:         return fail(h, .Limit)
	case .Out_Of_Memory: return fail(h, .Out_Of_Memory)
	}
	out, n, code := inspect_bytes(snap.bytes, a)
	if code != .None { return fail(h, code) }
	defer delete(out, a)
	if !h.write(h.ctx, .Out, string(out[:n])) { return fail(h, .Write_Failed) }
	return 0
}
