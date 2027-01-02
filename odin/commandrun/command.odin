// Package commandrun runs one program from a stated argument list and turns its
// end into bounded text. It imports only core and vendor/miko/process: no plan,
// scheduler or journal (docs/migration/noko-command-steps.md sections 6.1 and 8).
package commandrun

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

KEEP_BYTES    :: 4097 // 4096 text bytes and one final LF
MAX_SECRET    :: 4096
CAPTURE_BYTES :: KEEP_BYTES + MAX_SECRET
RESULT_BYTES  :: 4096
ESCAPED_ROOM  :: 3936

Env_Entry :: struct {name, value: string}
// cwd is absolute. stdin is written whole and then closed.
Directory_Identity :: struct {device, inode: u64}
Directory_Pin :: struct {root: string, root_identity, cwd_identity: Directory_Identity}
Request   :: struct {argv: []string, cwd: string, env: []Env_Entry, stdin: []u8, pin: Directory_Pin}
End_Kind    :: enum u8 {Exited, Signalled, Spawn_Failed, Timed_Out}
Spawn_Stage :: enum u8 {None, Pipe, Fork, Chdir, Exec}
// code: exit status, signal number or errno.
End  :: struct {kind: End_Kind, stage: Spawn_Stage, code: i32, timeout_ms: u64}
Form :: enum u8 {Stdout, Status, Report}
// sink, when set, is given every output byte before the head is kept. It is for
// callers that need more than the head; a command step leaves it nil.
Sink    :: #type proc(ctx: rawptr, data: []u8)
Capture :: struct {data: [CAPTURE_BYTES]u8, n: int, total: u64, sink: Sink, sink_ctx: rawptr}

// Keeps the head and counts every byte, saturating.
capture_add :: proc(c: ^Capture, data: []u8) {
	if c.sink != nil {c.sink(c.sink_ctx, data)}
	room := CAPTURE_BYTES - c.n
	if room > 0 {
		c.n += copy(c.data[c.n:], data[:min(room, len(data))])
	}
	added := u64(len(data))
	c.total = max(u64) if added > max(u64) - c.total else c.total + added
}

// Every match of every secret is found on the original bytes first and then
// overwritten with '*', so overlapping secrets are both covered. Lengths stay.
mask_secrets :: proc(c: ^Capture, secrets: []string) {
	marked: [CAPTURE_BYTES]bool
	text := string(c.data[:c.n])
	for secret in secrets {
		if len(secret) == 0 || len(secret) > len(text) {continue}
		for start in 0 ..= len(text) - len(secret) {
			if text[start:start + len(secret)] != secret {continue}
			for i in start ..< start + len(secret) {marked[i] = true}
		}
	}
	for i in 0 ..< c.n {
		if marked[i] {c.data[i] = '*'}
	}
}

@(private)
Writer :: struct {dst: []u8, n: int, ok: bool}

@(private)
put :: proc(w: ^Writer, s: string) {
	if !w.ok || len(s) > len(w.dst) - w.n {
		w.ok = false
		return
	}
	w.n += copy(w.dst[w.n:], s)
}

@(private)
put_int :: proc(w: ^Writer, v: i64) {
	if v < 0 {
		put(w, "-")
		put_uint(w, u64(-v))
		return
	}
	put_uint(w, u64(v))
}

@(private)
put_uint :: proc(w: ^Writer, v: u64) {
	digits: [20]u8
	at := len(digits)
	n := v
	for {
		at -= 1
		digits[at] = '0' + u8(n % 10)
		n /= 10
		if n == 0 {break}
	}
	put(w, string(digits[at:]))
}

@(private)
STAGE_NAMES := [Spawn_Stage]string{.None = "none", .Pipe = "pipe", .Fork = "fork", .Chdir = "chdir", .Exec = "exec"}

// The escaped form of the visible output, at most ESCAPED_ROOM bytes. A
// character that does not fit whole is dropped with everything after it.
@(private)
escape_output :: proc(dst: []u8, c: ^Capture) -> (n: int, truncated, replaced: bool) {
	window := string(c.data[:min(c.n, KEEP_BYTES)])
	cut := c.total > u64(len(window))
	at := 0
	piece: [8]u8
	for at < len(window) {
		r, size := utf8.decode_rune_in_string(window[at:])
		invalid := r == utf8.RUNE_ERROR && size == 1
		if invalid && cut && !utf8.full_rune(transmute([]u8)window[at:]) {
			truncated = true // an incomplete character at the cut
			return
		}
		length := 0
		if invalid {
			length = copy(piece[:], "\ufffd")
		} else {
			switch r {
			case '"':  length = copy(piece[:], `\"`)
			case '\\': length = copy(piece[:], `\\`)
			case '\n': length = copy(piece[:], `\n`)
			case '\r': length = copy(piece[:], `\r`)
			case '\t': length = copy(piece[:], `\t`)
			case 0 ..< 0x20:
				hex := "0123456789abcdef"
				length = copy(piece[:], `\u00`)
				piece[length] = hex[u8(r) >> 4]
				piece[length + 1] = hex[u8(r) & 15]
				length += 2
			case:
				length = copy(piece[:], window[at:at + size])
			}
		}
		if length > ESCAPED_ROOM - n || length > len(dst) - n {
			truncated = true
			return
		}
		n += copy(dst[n:], piece[:length])
		replaced |= invalid
		at += size
	}
	truncated = cut
	return
}

// The one-line JSON report of an end, at most RESULT_BYTES bytes.
render_report :: proc(dst: []u8, end: End, c: ^Capture) -> (n: int, ok: bool) {
	return render_report_text(dst, end, c, true)
}

@(private)
render_report_text :: proc(dst: []u8, end: End, c: ^Capture, show_stdout: bool) -> (n: int, ok: bool) {
	escaped: [ESCAPED_ROOM]u8
	defer mem.zero_explicit(&escaped, size_of(escaped))
	size, truncated, replaced := escape_output(escaped[:], c)
	w := Writer{dst = dst[:min(len(dst), RESULT_BYTES)], ok = true}
	switch end.kind {
	case .Exited:
		put(&w, `{"status":"exited","code":`)
		put_int(&w, i64(end.code))
	case .Signalled:
		put(&w, `{"status":"signalled","signal":`)
		put_int(&w, i64(end.code))
	case .Spawn_Failed:
		put(&w, `{"status":"spawn_failed","stage":"`)
		put(&w, STAGE_NAMES[end.stage])
		put(&w, `","errno":`)
		put_int(&w, i64(end.code))
	case .Timed_Out:
		put(&w, `{"status":"timed_out","timeoutMs":`)
		put_uint(&w, end.timeout_ms)
	}
	put(&w, `,"stdoutBytes":`)
	put_uint(&w, c.total)
	put(&w, `,"stdoutTruncated":`)
	put(&w, "true" if truncated else "false")
	put(&w, `,"stdoutReplaced":`)
	put(&w, "true" if replaced else "false")
	put(&w, `,"stdout":"`)
	if show_stdout {put(&w, string(escaped[:size]))}
	put(&w, `"}`)
	return w.n, w.ok
}

@(private)
render_status :: proc(dst: []u8, end: End) -> (n: int, ok: bool) {
	w := Writer{dst = dst[:min(len(dst), RESULT_BYTES)], ok = true}
	switch end.kind {
	case .Exited:
		put(&w, "exited:")
		put_int(&w, i64(end.code))
	case .Signalled:
		put(&w, "signalled:")
		put_int(&w, i64(end.code))
	case .Spawn_Failed:
		put(&w, "spawn_failed:")
		put(&w, STAGE_NAMES[end.stage])
		put(&w, ":")
		put_int(&w, i64(end.code))
	case .Timed_Out:
		put(&w, "timed_out")
	}
	return w.n, w.ok
}

// The stdout form: the whole output, less one final LF, as step text.
@(private)
render_stdout :: proc(dst: []u8, c: ^Capture) -> (n: int, ok: bool) {
	if c.total > KEEP_BYTES || u64(c.n) < c.total {return 0, false}
	text := string(c.data[:c.n])
	if len(text) > 0 && text[len(text) - 1] == '\n' {text = text[:len(text) - 1]}
	if len(text) == 0 || len(text) > RESULT_BYTES || len(dst) < len(text) {return 0, false}
	if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 || len(strings.trim_space(text)) == 0 {
		return 0, false
	}
	return copy(dst, text), true
}

// The step text of an end. failed means the step fails and dst holds the
// report. ok is false only when dst cannot hold the result.
render_result :: proc(dst: []u8, form: Form, accept_any: bool, end: End, c: ^Capture) -> (n: int, failed: bool, ok: bool) {
	succeeded := end.kind == .Exited && end.code == 0
	if succeeded || accept_any {
		switch form {
		case .Stdout:
			// "any" with stdout is refused by the compiler.
			if succeeded {
				if size, good := render_stdout(dst, c); good {return size, false, true}
			}
		case .Status:
			size, good := render_status(dst, end)
			return size, false, good
		case .Report:
			size, good := render_report(dst, end, c)
			return size, false, good
		}
	}
	size, good := render_report(dst, end, c)
	return size, true, good
}

// The bytes of a report before its stdout member. No user data precedes it.
report_metadata :: proc(report: []u8) -> (prefix: string, ok: bool) {
	text := string(report)
	at := strings.index(text, `,"stdout":`)
	if at < 0 || !strings.has_prefix(text, `{"status":"`) {return "", false}
	return text[:at], true
}
