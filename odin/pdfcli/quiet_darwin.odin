#+build darwin
package pdfcli

// The stderr guard and the native calls made under it.
//
// CoreGraphics and PDFKit print their own diagnostics ("CoreGraphics PDF has
// logged an error ...") on file descriptor 2. Design section 10 forbids native
// error text on stderr, so descriptor 2 points at /dev/null during every
// native call and is restored before this process writes anything itself. The
// process is single threaded, so nothing else can write meanwhile.
//
// Only a closed descriptor 2 (fstat fails with EBADF) needs no guard. Any other
// failure to set the guard up fails closed: the native call is not made. A
// closed descriptor 0 or 1 stays closed: the temporary /dev/null and saved
// descriptors may take those slots during the native call, but both are closed
// again by quiet_end or on every failure path. Our own writes to a closed stdout
// or stderr fail with EBADF and are reported by exit code.
//
// A failed restore or close refuses the result of the native call, and what that
// call acquired is released. An interrupted call is tried HOST_TRIES times; a
// close is tried once.

import "core:c"
import "core:mem"
import "../pdfinspect"
import pdf "../../vendor/odin-pdf"

// Every err is 0 on success and the errno otherwise.
@(private)
Quiet_Calls :: struct {
	// lifetime: the caller of the guarded operation owns `user` and outlives it.
	user:      rawptr,
	stat:      proc(user: rawptr, fd: c.int) -> (err: c.int),
	open_null: proc(user: rawptr) -> (fd: c.int, err: c.int),
	dup:       proc(user: rawptr, fd: c.int) -> (copy: c.int, err: c.int),
	dup2:      proc(user: rawptr, from, to: c.int) -> (err: c.int),
	close:     proc(user: rawptr, fd: c.int) -> (err: c.int),
}

// The native library, replaceable by a test.
@(private)
Native_Calls :: struct {
	// lifetime: the caller of the guarded operation owns `user` and outlives it.
	user:     rawptr,
	load:     proc(user: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts),
	geometry: proc(user: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool),
	text:     proc(user: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units,
	outline:  proc(user: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result,
	agrees:   proc(user: rawptr, bytes: []u8, pages: int) -> bool,
	close:    proc(user: rawptr, doc: ^Doc),
}

@(private)
Quiet :: struct {
	calls:  Quiet_Calls,
	saved:  c.int,
	active: bool,
}

@(private)
quiet_dup2 :: proc(calls: Quiet_Calls, from, to: c.int) -> (err: c.int) {
	for _ in 0 ..< HOST_TRIES {
		err = calls.dup2(calls.user, from, to)
		if err != EINTR {
			break
		}
	}
	return
}

@(private)
quiet_begin :: proc(calls: Quiet_Calls) -> (q: Quiet, ok: bool) {
	err: c.int
	for _ in 0 ..< HOST_TRIES {
		err = calls.stat(calls.user, 2)
		if err != EINTR {
			break
		}
	}
	if err != 0 {
		// EBADF: stderr is closed, native text has nowhere to go. Any other
		// error: the state of descriptor 2 is unknown, so refuse.
		return {}, err == EBADF
	}
	null, saved: c.int
	for _ in 0 ..< HOST_TRIES {
		null, err = calls.open_null(calls.user)
		if err != EINTR {
			break
		}
	}
	if err != 0 {
		return {}, false
	}
	for _ in 0 ..< HOST_TRIES {
		saved, err = calls.dup(calls.user, 2)
		if err != EINTR {
			break
		}
	}
	if err != 0 {
		_ = calls.close(calls.user, null)
		return {}, false
	}
	if quiet_dup2(calls, null, 2) != 0 {
		_ = calls.close(calls.user, saved)
		_ = calls.close(calls.user, null)
		return {}, false
	}
	if calls.close(calls.user, null) != 0 {
		_ = quiet_dup2(calls, saved, 2)
		_ = calls.close(calls.user, saved)
		return {}, false
	}
	return Quiet{calls = calls, saved = saved, active = true}, true
}

// False when stderr may not have been restored or the saved copy not released.
@(private)
quiet_end :: proc(q: Quiet) -> (clean: bool) {
	if !q.active {
		return true
	}
	restored := quiet_dup2(q.calls, q.saved, 2) == 0
	closed := q.calls.close(q.calls.user, q.saved) == 0
	return restored && closed
}

// Releases `doc` exactly once, silenced when stderr can be guarded. False when
// the guard could not be set up or stderr could not be restored. A closed
// stderr needs no guard and stays closed.
@(private)
close_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, doc: ^Doc) -> bool {
	q, quiet := quiet_begin(calls)
	native.close(native.user, doc)
	clean := quiet_end(q) // an inactive guard has nothing to undo
	return quiet && clean
}

@(private)
load_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	q, ok := quiet_begin(calls)
	if !ok {
		return {}, Doc_Facts{status = .No_Memory}
	}
	doc, facts := native.load(native.user, bytes, want_text)
	if !quiet_end(q) {
		if facts.status == .Ok {
			native.close(native.user, &doc)
		}
		return {}, Doc_Facts{status = .No_Memory}
	}
	return doc, facts
}

// `doc` is borrowed.
@(private)
geometry_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	q, quiet := quiet_begin(calls)
	if !quiet {
		return {}, {}, 0, false
	}
	got_crop, got_media, got_angle, got := native.geometry(native.user, doc, page)
	if !quiet_end(q) {
		return {}, {}, 0, false
	}
	return got_crop, got_media, got_angle, got
}

@(private)
text_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	q, ok := quiet_begin(calls)
	if !ok {
		return Page_Units{status = .No_Memory}
	}
	units := native.text(native.user, doc, page, max_units, a)
	if !quiet_end(q) {
		if units.units != nil {
			delete(units.units, a)
		}
		return Page_Units{status = .No_Memory}
	}
	return units
}

@(private)
outline_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, doc: Doc, a: mem.Allocator) -> Outline_Result {
	q, ok := quiet_begin(calls)
	if !ok {
		return Outline_Result{status = .No_Memory} // the guard failed: no native call
	}
	result := native.outline(native.user, doc, a)
	if !quiet_end(q) {
		pdf.release_outline(&result)
		return Outline_Result{status = .No_Memory}
	}
	return result
}

@(private)
agree_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, bytes: []u8, pages: int) -> bool {
	q, ok := quiet_begin(calls)
	if !ok {
		return false
	}
	agreed := native.agrees(native.user, bytes, pages)
	clean := quiet_end(q)
	return agreed && clean
}

// A plain output must open with its page count; an encrypted one must be seen
// as encrypted. The document is released under the guard.
@(private)
write_agree_guarded :: proc(calls: Quiet_Calls, native: Native_Calls, bytes: []u8, pages: int, encrypted: bool) -> bool {
	q, ok := quiet_begin(calls)
	if !ok {
		return false
	}
	doc, facts := native.load(native.user, bytes, false)
	agreed := facts.status == .Encrypted if encrypted else facts.status == .Ok && facts.page_count == u64(pages)
	if facts.status == .Ok {
		native.close(native.user, &doc)
	}
	clean := quiet_end(q)
	return agreed && clean
}

@(private)
real_quiet_calls :: proc() -> Quiet_Calls {
	stat :: proc(user: rawptr, fd: c.int) -> c.int {
		st: Stat_Words
		return c_errno_loc()^ if c_fstat(fd, raw_data(st[:])) != 0 else 0
	}
	open_null :: proc(user: rawptr) -> (c.int, c.int) {
		fd := c_open(cstring("/dev/null"), O_WRONLY | O_CLOEXEC)
		return fd, c_errno_loc()^ if fd < 0 else 0
	}
	dup :: proc(user: rawptr, fd: c.int) -> (c.int, c.int) {
		copy := c_dup(fd)
		return copy, c_errno_loc()^ if copy < 0 else 0
	}
	dup2 :: proc(user: rawptr, from, to: c.int) -> c.int {
		return c_errno_loc()^ if c_dup2(from, to) < 0 else 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		return c_errno_loc()^ if c_close(fd) != 0 else 0
	}
	return Quiet_Calls{stat = stat, open_null = open_null, dup = dup, dup2 = dup2, close = close}
}

@(private)
real_native_calls :: proc() -> Native_Calls {
	load :: proc(user: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
		return native_load(bytes, want_text)
	}
	geometry :: proc(user: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
		return native_geometry(doc, page)
	}
	text :: proc(user: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
		return native_text(doc, page, max_units, a)
	}
	outline :: proc(user: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result {
		return native_outline(doc, a)
	}
	agrees :: proc(user: rawptr, bytes: []u8, pages: int) -> bool {
		return pdfinspect.native_agrees(bytes, pages)
	}
	close :: proc(user: rawptr, doc: ^Doc) {
		native_close(doc)
	}
	return Native_Calls{load = load, geometry = geometry, text = text, outline = outline, agrees = agrees, close = close}
}
