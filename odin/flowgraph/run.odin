package flowgraph

import "core:mem"

// The only effect sequence: route argv, read one snapshot, build the whole
// result, write it. All effects go through Host so tests can inject read,
// allocation and write failures. Plain inspect keeps the legacy preview
// for unversioned input and admits versioned input through read_view.
// Strict inspect (--file) always submits to the compiler and reports the
// full first diagnostic. Nothing from argv, the path, the file or the OS
// reaches a diagnostic beyond the compiler's fixed spellings.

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
	// Strict opens (O_NOFOLLOW, local volume). Nil falls back to snapshot
	// so injected test hosts keep working.
	snapshot_strict: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot,
	write:           proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
}

Route :: enum u8 {
	Usage,
	Help,
	Inspect,
	Validate_Help,
	Validate,
	Inspect_Strict,
}

// Match the borrowed tail (argv after `workflow`) literally, with fixed
// option order for the strict forms. Rejections happen before any IO.
route_ex :: proc(tail: []string) -> (r: Route, path: string, check_agent: bool) {
	switch len(tail) {
	case 1:
		if tail[0] == "--help" || tail[0] == "-h" { return .Help, "", false }
	case 2:
		if tail[0] == "inspect" && valid_path_arg(tail[1]) { return .Inspect, tail[1], false }
		if tail[0] == "validate" && tail[1] == "--help" { return .Validate_Help, "", false }
	case 3:
		if tail[0] == "inspect" && tail[1] == "--file" && valid_path_arg(tail[2]) { return .Inspect_Strict, tail[2], false }
		if tail[0] == "validate" && tail[1] == "--file" && valid_path_arg(tail[2]) { return .Validate, tail[2], false }
	case 4:
		if tail[0] == "inspect" && tail[1] == "--check-agent" && tail[2] == "--file" && valid_path_arg(tail[3]) { return .Inspect_Strict, tail[3], true }
		if tail[0] == "validate" && tail[1] == "--check-agent" && tail[2] == "--file" && valid_path_arg(tail[3]) { return .Validate, tail[3], true }
	}
	return .Usage, "", false
}

// Legacy two-value routing retained for existing callers: strict inspect
// reports as Inspect, validate help as Help, validate as Usage.
route :: proc(tail: []string) -> (r: Route, path: string) {
	r2, p2, _ := route_ex(tail)
	#partial switch r2 {
	case .Inspect_Strict: return .Inspect, p2
	case .Validate_Help:  return .Help, ""
	case .Validate:       return .Usage, ""
	case:                 return r2, p2
	}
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
	if s.backing != nil {
		mem.zero_explicit(raw_data(s.backing), len(s.backing))
		delete(s.backing, a)
	}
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

// Strict diagnostic line: `noko: workflow: <describe>\n`, exit 1.
@(private)
fail_detail :: proc(h: Host, d: ^Detail) -> int {
	buf: [8256]u8
	w := Writer{buf = buf[:]}
	put_str(&w, "noko: workflow: ")
	put(&w, d.buf[:d.n])
	put_str(&w, "\n")
	_ = h.write(h.ctx, .Err, string(w.buf[:w.n]))
	return 1
}

execute :: proc(h: Host, tail: []string, a: mem.Allocator) -> int {
	r, path, check_agent := route_ex(tail)
	#partial switch r {
	case .Usage:
		return fail(h, .Usage)
	case .Help:
		if !h.write(h.ctx, .Out, HELP_TEXT) { return fail(h, .Write_Failed) }
		return 0
	case .Validate_Help:
		if !h.write(h.ctx, .Out, VALIDATE_HELP_TEXT) { return fail(h, .Write_Failed) }
		return 0
	case .Inspect:
	}
	if len(path) > MAX_PATH_BYTES { return fail(h, .Io) }

	if r == .Validate || r == .Inspect_Strict {
		snap_fn := h.snapshot_strict
		if snap_fn == nil { snap_fn = h.snapshot }
		snap := snap_fn(h.ctx, path, a)
		defer release_snapshot(snap, a)
		switch snap.status {
		case .Ok:
		case .Io:            return fail(h, .Io)
		case .Out_Of_Memory: return fail(h, .Out_Of_Memory)
		case .Limit:
			detail: Detail
			_ = strict_limit_detail(&detail)
			return fail_detail(h, &detail)
		}
		res: Read_Result
		detail: Detail
		code := read_view(snap.bytes, .Strict, check_agent, &res, &detail, a)
		if code != .None {
			if detail.n > 0 { return fail_detail(h, &detail) }
			return fail(h, code)
		}
		buf: [512]u8
		n, ok := render_summary(&res, buf[:], r == .Inspect_Strict)
		if !ok { return fail(h, .Internal) }
		if !h.write(h.ctx, .Out, string(buf[:n])) { return fail(h, .Write_Failed) }
		return 0
	}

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
