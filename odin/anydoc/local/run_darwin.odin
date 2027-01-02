#+build darwin
// Darwin adapter of the local Anydoc connector. The only package that performs I/O.
//
// Capability: the host lends one pinned directory descriptor (owner-only, owned by the
// effective uid, opened without following links, exclusive custody, no permissive ACLs,
// no concurrent writers or device creation). The request carries no root and no path.
// Leaf names are resolved relative to that descriptor with no-follow flags. This is not
// a snapshot against a hostile writer running as the same user; see contract.md.
package anydoc_local

import "base:runtime"
import "core:sys/posix"
import pdf "../../../vendor/odin-pdf"
import anydoc ".."
import office "../office"

Grant :: struct {
	dir:  i32, // borrowed descriptor, never closed here
	read: bool,
}

// Polled before the first item and between items. Borrowed for the whole run.
Probe :: struct {
	ctx:       rawptr,
	cancelled: proc(ctx: rawptr) -> bool,
}

// Test seams, compiled only with -define:ANYDOC_HOOKS=true. They never exist in production.
HOOKS :: #config(ANYDOC_HOOKS, false)

Stage :: enum u8 {
	// Before any stat of a leaf by name; index is -1.
	Before_Leaf,
	After_Precheck,
	After_Open,
	After_Read,
}

Hook :: struct {
	ctx:  rawptr,
	call: proc(ctx: rawptr, stage: Stage, index: int),
	// Asked after the input of an item was really closed: true reports that
	// close as failed.
	close_fails: proc(ctx: rawptr, index: int) -> bool,
}

when HOOKS {
	@(private)
	hook: Hook
	set_hook :: proc(h: Hook) {hook = h}
}

@(private)
fire :: proc(stage: Stage, index: int) {
	when HOOKS {
		if hook.call != nil {hook.call(hook.ctx, stage, index)}
	}
}

@(private)
READ_CHUNK :: 1 << 20

@(private)
Meta :: struct {
	device, inode, links: u64,
	size:                 i64,
	uid, mode:            u32,
}

@(private)
meta_of :: proc(s: posix.stat_t) -> Meta {
	return Meta {
		device = u64(u32(s.st_dev)),
		inode = u64(s.st_ino),
		links = u64(s.st_nlink),
		size = i64(s.st_size),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
	}
}

@(private) EINTR_RETRIES :: 16

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for _ in 0 ..= EINTR_RETRIES {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {return meta_of(s), true}
		if posix.errno() != .EINTR {return {}, false}
	}
	return {}, false
}

// Closes the input of item `index`. It is tried once: after a failure the state
// of the descriptor is unspecified, and its number may already be in use again.
@(private)
close_input :: proc(fd: i32, index: int) -> bool {
	closed := posix.close(posix.FD(fd)) == .OK
	when HOOKS {
		if hook.close_fails != nil && hook.close_fails(hook.ctx, index) {return false}
	}
	return closed
}

// found=false with ok=true means the name does not exist.
@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	fire(.Before_Leaf, -1)
	for _ in 0 ..= EINTR_RETRIES {
		s: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {
			return meta_of(s), true, true
		}
		err := posix.errno()
		if err == .ENOENT {return {}, false, true}
		if err != .EINTR {return {}, false, false}
	}
	return {}, false, false
}

@(private)
facts_of :: proc(m: Meta, euid: u32, dir_device: u64) -> anydoc.File_Facts {
	return anydoc.File_Facts{mode = m.mode, uid = m.uid, euid = euid, links = m.links, device = m.device, dir_device = dir_device, size = m.size}
}

@(private)
Run :: struct {
	req:        ^anydoc.Request,
	dir:        i32,
	euid:       u32,
	dir_device: u64,
	batch:      ^anydoc.Batch,
	allocator:  runtime.Allocator,
}

// Admit, then run the batch in order. The returned batch is caller-owned: release it once
// with anydoc.batch_release. A rejected or allocation-failed run returns a zero batch and
// has touched no input. `request`, `grant` and `probe` are borrowed through the return.
run :: proc(request: ^anydoc.Request, grant: ^Grant, probe: ^Probe, allocator := context.allocator) -> (batch: anydoc.Batch, reject: anydoc.Reject) {
	granted := grant != nil && grant.read && grant.dir >= 0
	// The seeded defect of the rejection observer: the first name is looked at
	// before the whole batch was admitted.
	when anydoc.MUTANT == "early_leaf" {
		if granted && len(request.names) > 0 {
			early: [anydoc.MAX_NAME_BYTES + 1]u8
			copy(early[:anydoc.MAX_NAME_BYTES], request.names[0])
			_, _, _ = named_meta(grant.dir, cstring(&early[0]))
		}
	}
	if r := anydoc.admit(request, granted); r != .None {return {}, r}
	euid := u32(posix.geteuid())
	dm, dok := fd_meta(grant.dir)
	if !dok || !anydoc.dir_ok(anydoc.Dir_Facts{mode = dm.mode, uid = dm.uid, euid = euid}) {return {}, .Bad_Directory}

	n := len(request.names)
	arena := 0
	if request.operation == .Convert {arena = int(anydoc.arena_bytes(request.limits, n))}
	b, ok := anydoc.batch_make(n, arena, allocator)
	if !ok {return {}, .Allocation}

	ctx := Run {
		req        = request,
		dir        = grant.dir,
		euid       = euid,
		dir_device = dm.device,
		batch      = &b,
		allocator  = allocator,
	}
	st := anydoc.state_init(request.policy, u32(n))
	// Every iteration either finishes or commits one more item, so 2n+2 bounds the loop.
	for _ in 0 ..< 2 * n + 2 {
		cancel := probe != nil && probe.cancelled != nil && probe.cancelled(probe.ctx)
		eff: anydoc.Effect
		st, eff = anydoc.advance(st, anydoc.Event{kind = .Poll, cancel = cancel})
		if eff == .Finished {break}
		if eff != .Start_Item {break}
		index := int(st.completed)
		item := process(&ctx, index)
		b.items[index] = item
		kind := anydoc.Event_Kind.Commit_Ok
		if item.failure != .None {kind = .Commit_Failed}
		st, eff = anydoc.advance(st, anydoc.Event{kind = kind})
		b.completed = int(st.completed)
		if eff == .Finished {break}
	}
	b.completed = int(st.completed)
	b.succeeded = int(st.succeeded)
	b.failed = int(st.failed)
	b.reason = anydoc.phase_reason(st.phase)
	return b, .None
}

@(private)
open_failure :: proc() -> anydoc.Failure {
	#partial switch posix.errno() {
	case .ELOOP, .ENOTDIR, .EMLINK, .EACCES, .EPERM:
		return .Denied
	}
	return .Io
}

// Opens one input, works on the held descriptor and closes it before the item is
// returned. An item whose input does not close is Io and publishes nothing; its
// debits stay. An item that failed already keeps its failure.
@(private)
process :: proc(c: ^Run, index: int) -> anydoc.Item {
	l := c.req.limits
	b := &c.batch.budget
	name := c.req.names[index]
	nbuf: [anydoc.MAX_NAME_BYTES + 1]u8
	copy(nbuf[:], name)
	cname := cstring(&nbuf[0])
	detect_only := c.req.operation == .Detect

	// Precheck relative to the directory, never following a link.
	pre, found, ok := named_meta(c.dir, cname)
	if !ok || !found {return {failure = .Io}}
	// Detect reads a bounded head (and, for an EPUB candidate, more) and charges it below, so admission is checked against
	// an empty budget and cannot refuse on earlier items' usage. Convert admits against the live budget.
	admit_budget := b^
	if detect_only {admit_budget = {}}
	if v := anydoc.admit_read(facts_of(pre, c.euid, c.dir_device), l, admit_budget); v != .Ok {
		return {failure = anydoc.verdict_failure(v)}
	}
	fire(.After_Precheck, index)

	fd := i32(posix.openat(posix.FD(c.dir), cname, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {failure = open_failure()}}
	item := process_held(c, index, fd, pre, admit_budget)
	if !close_input(fd, index) && item.failure == .None {return {failure = .Io}}
	return item
}

// Everything done with the open input. `fd` is borrowed: `process` closes it.
// The returned Markdown borrows the batch arena, never the input.
@(private)
process_held :: proc(c: ^Run, index: int, fd: i32, pre: Meta, admit_budget: anydoc.Budget) -> anydoc.Item {
	l := c.req.limits
	b := &c.batch.budget
	name := c.req.names[index]
	detect_only := c.req.operation == .Detect
	fire(.After_Open, index)

	// The descriptor must be the file that was checked.
	opened, mok := fd_meta(fd)
	if !mok {return {failure = .Io}}
	if f := held_failure(c, opened, admit_budget); f != .None {return {failure = f}}
	if opened.device != pre.device || opened.inode != pre.inode || opened.size != pre.size {return {failure = .Io}}
	size := u64(opened.size)

	if detect_only {
		want := min(size, anydoc.DETECT_HEAD_BYTES)
		if !anydoc.charge_input(b, l, want) || !anydoc.charge_work(b, l, want) {return {failure = .Limit}}
		head: [anydoc.EPUB_MARKER_BYTES]u8 // the early marker read extends the same buffer
		got, f := read_exact(fd, head[:int(want)], b, l)
		if f != .None {return {failure = f}}
		if u64(got) != want {return {failure = .Io}}
		if anydoc.epub_candidate(name, head[:int(want)]) {
			return detect_epub(c, index, fd, opened, head[:], int(want))
		}
		fire(.After_Read, index)
		// The head answers only for the file that was admitted.
		if rc := recheck(c, fd, opened, admit_budget); rc != .None {return {failure = rc}}
		if of := anydoc.office_candidate(name, head[:int(want)]); of != .Unknown {
			return {format = of, input_bytes = size}
		}
		format, df := anydoc.detect(name, head[:int(want)])
		return {format = format, failure = df, input_bytes = size}
	}

	input, lf := load_input(c, index, fd, opened, admit_budget, nil)
	defer delete(input, c.allocator)
	if lf != .None {return {failure = lf}}

	head := input[:min(len(input), anydoc.DETECT_HEAD_BYTES)]
	format: anydoc.Format
	if anydoc.epub_candidate(name, head) {
		if f := convert_marker(input, b, l); f != .None {return {failure = f}}
		format = .Epub
	} else if of := anydoc.office_candidate(name, head); of != .Unknown {
		format = of
	} else {
		df: anydoc.Failure
		format, df = anydoc.detect(name, head)
		if df != .None {return {failure = df}}
		if !anydoc.magic_matches(format, input) {return {failure = .Malformed}}
	}
	allowance := anydoc.output_allowance(l, b^)
	if allowance == 0 {return {failure = .Limit}}
	offset := int(b.output)
	out := c.batch.arena[offset:offset + int(allowance)]

	res: anydoc.Convert_Result
	#partial switch format {
	case .Pdf:
		res = convert_pdf(input, out, b, l, c.allocator)
	case .Epub:
		res = epub_convert(input, out, b, l, c.allocator)
	case .Doc, .Docx, .Ppt, .Pptx, .Excel, .Odt, .Ods, .Odp:
		res = office.convert(format, input, out, b, l, c.allocator)
	case:
		res = anydoc.convert_textual(format, input, out, b, l)
	}
	// Emitted bytes stay charged even when the item fails and is rolled back.
	_ = anydoc.charge(&b.output, l.batch_output_bytes, u64(res.charged))
	if res.failure != .None {return {failure = res.failure}}
	return anydoc.Item{format = format, input_bytes = size, markdown = c.batch.arena[offset:offset + res.length], truncated = res.truncated}
}

// Admission of a held descriptor. Without any name left the file was replaced or removed
// after the open: the input changed, which is not a forbidden link.
@(private)
held_failure :: proc(c: ^Run, m: Meta, admit: anydoc.Budget) -> anydoc.Failure {
	if m.links == 0 {return .Io}
	return anydoc.verdict_failure(anydoc.admit_read(facts_of(m, c.euid, c.dir_device), c.req.limits, admit))
}

// After the reads: the descriptor is still an admitted file, the one `opened`, at its size.
@(private)
recheck :: proc(c: ^Run, fd: i32, opened: Meta, admit: anydoc.Budget) -> anydoc.Failure {
	last, ok := fd_meta(fd)
	if !ok {return .Io}
	if f := held_failure(c, last, admit); f != .None {return f}
	if last.device != opened.device || last.inode != opened.inode || last.size != opened.size {return .Io}
	return .None
}

// Fill dst completely or fail. Every attempt, including an interrupted one, is charged.
@(private)
read_exact :: proc(fd: i32, dst: []u8, b: ^anydoc.Budget, l: anydoc.Limits) -> (done: int, f: anydoc.Failure) {
	for done < len(dst) {
		want := min(len(dst) - done, READ_CHUNK)
		n, rf := read_some(fd, dst[done:done + want], b, l)
		if rf != .None {return done, rf}
		if n == 0 {return done, .Io} // short EOF
		done += n
	}
	return done, .None
}

@(private)
read_some :: proc(fd: i32, dst: []u8, b: ^anydoc.Budget, l: anydoc.Limits) -> (n: int, f: anydoc.Failure) {
	for {
		if !anydoc.charge_read(b, l) {return 0, .Limit}
		got := posix.read(posix.FD(fd), raw_data(dst), uint(len(dst)))
		if got >= 0 {return int(got), .None}
		if posix.errno() != .EINTR {return 0, .Io}
	}
}

// Text only, through the pinned odin-pdf: open_bytes with encryption disallowed, one-based
// pages in order, at most 1,000 pages per batch and 1,000,000 UTF-16 units per page. Each
// text call is debited before dispatch and its units are freed before the next page. The
// bytes stay live until close. No raw stream scanning and no OCR. Native framework time
// and memory are outside this accounting.
@(private)
convert_pdf :: proc(input: []u8, out: []u8, b: ^anydoc.Budget, l: anydoc.Limits, allocator: runtime.Allocator) -> anydoc.Convert_Result {
	if !anydoc.charge_work(b, l, u64(len(input))) {return {failure = .Limit}}
	pages_left := anydoc.PDF_BATCH_PAGES - min(b.pages, anydoc.PDF_BATCH_PAGES)
	if pages_left == 0 {return {failure = .Limit}}
	doc, facts := pdf.open_bytes(input, pdf.Options{text = true, text_page_limit = pages_left})
	switch facts.status {
	case .Ok:
	case .Invalid:
		return {failure = .Malformed}
	case .Encrypted:
		return {failure = .Encrypted}
	case .No_Memory:
		return {failure = .Allocation}
	}
	defer pdf.close(&doc)
	if !anydoc.charge_pages(b, facts.page_count) {return {failure = .Limit}}
 // lifetime: doc is owned by convert_pdf and stays live through all synchronous reads.
 return pdf_write_pages(pdf_native_read, &doc, facts.page_count, out, b, l, allocator)
}

@(private)
pdf_native_read :: proc(ctx: rawptr, page: u32, count: u64, allocator: runtime.Allocator) -> pdf.Page_Units {
 // lifetime: ctx borrows the document owned by convert_pdf for this synchronous call.
 return pdf.text((cast(^pdf.Document)ctx)^, page, count, allocator)
}

// The reader and its context are borrowed synchronously. Each owned result is released
// before another read. A short prefix is appended only when it already proves loss.
@(private)
pdf_write_pages :: proc(read: proc(rawptr, u32, u64, runtime.Allocator) -> pdf.Page_Units, ctx: rawptr, pages: u64, out: []u8, b: ^anydoc.Budget, l: anydoc.Limits, allocator: runtime.Allocator) -> anydoc.Convert_Result {
 sink := anydoc.Sink{buf = out, active = true}
 request_units := min(anydoc.PDF_PAGE_UNITS, u64(len(out)) + 1)
 failure := anydoc.Failure.None
 for page in u64(1) ..= pages {
  if !anydoc.charge_work(b, l, request_units) {failure = .Limit; break}
  text := read(ctx, u32(page), request_units, allocator)
  if text.status != .Ok {
   if text.status == .Missing {failure = .Missing_Text} else {failure = .Allocation}
   delete(text.units, allocator)
   break
  }
  total := text.total_units
  if total > anydoc.PDF_PAGE_UNITS {
   delete(text.units, allocator)
   failure = .Limit
   break
  }
  if u64(len(text.units)) > total || u64(len(text.units)) > request_units {
   delete(text.units, allocator)
   failure = .Malformed
   break
  }
  if u64(len(text.units)) < total {
   loss, inspect_failure := anydoc.pdf_prefix_loss(&sink, text.units, page == 1)
   if inspect_failure != .None {delete(text.units, allocator); failure = inspect_failure; break}
   if loss {
    // Retain the full allocation for deletion, excluding a split pair only from the view.
    view := text.units
    if len(view) > 0 && view[len(view)-1] >= 0xD800 && view[len(view)-1] <= 0xDBFF {view = view[:len(view)-1]}
    failure = anydoc.pdf_append_page(&sink, view, page == 1)
    sink.omitted = true
    sink.full = true
    delete(text.units, allocator)
    if failure != .None {break}
    continue
   }
   delete(text.units, allocator)
   if !anydoc.charge_work(b, l, total) {failure = .Limit; break}
   text = read(ctx, u32(page), total, allocator)
   if text.status != .Ok {
    if text.status == .Missing {failure = .Missing_Text} else {failure = .Allocation}
    delete(text.units, allocator)
    break
   }
   if text.total_units != total || u64(len(text.units)) != total {
    delete(text.units, allocator)
    failure = .Malformed
    break
   }
  }
  failure = anydoc.pdf_append_page(&sink, text.units, page == 1)
  delete(text.units, allocator)
  if failure != .None {break}
 }
 if failure != .None {return {charged = sink.high, failure = failure}}
 return {length = sink.len, charged = sink.high, truncated = sink.omitted}
}
