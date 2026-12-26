package pdfcli

import pdf "../../vendor/odin-pdf"

// The effect shell (design section 7). `execute` is the only effect sequence
// and every branch is taken on the return value of a machine procedure. It is
// written against `Host`, so package tests drive it without a process.
//
// Ownership (design 7, review R5):
//   - the snapshot buffer is freed exactly once, exactly when `snapshot`
//     returned .Ok, right after `load` (or right after `machine_snapshot` when
//     it refused to continue), before any `geometry` or `text` call;
//   - the document is released exactly once, exactly when `load` returned .Ok,
//     after the last page call and before any write, through `release` when the
//     host has it and `close` otherwise; a release that reports failure turns
//     an otherwise successful rendering into Native_Failed;
//   - the JSON line and the text buffers belong to `a` and are freed before
//     `execute` returns; per-page UTF-16 units are freed right after use;
//   - nothing reaches stdout before the machine reached Report.

import "core:mem"
import "../cliargs"

Stream :: enum u8 {
	Out,
	Err,
}

// `bytes` is a read-only view of the snapshot. `backing` is the exact
// allocation from `a` when it differs from the view (the real host allocates
// size + 1 bytes and views the first size); nil means `bytes` is the
// allocation. Both belong to the shell once status == .Ok.
Snapshot :: struct {
	status:  Snapshot_Status,
	bytes:   []u8,
	backing: []u8,
}

// Frees the exact original allocation, once.
@(private)
release_snapshot :: proc(snap: Snapshot, a: mem.Allocator) {
	if snap.backing != nil {
		delete(snap.backing, a)
	} else if snap.bytes != nil {
		delete(snap.bytes, a)
	}
}

Page_Units :: pdf.Page_Units

Host :: struct {
	ctx:      rawptr,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot,
	load:     proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts),
	geometry: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool),
	text:     proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units,
	outline:  proc(ctx: rawptr, doc: Doc, a: mem.Allocator) -> Outline_Result, // the result owns its rows
	close:    proc(ctx: rawptr, doc: ^Doc),
	release:  proc(ctx: rawptr, doc: ^Doc) -> bool, // optional checked `close`; releases in every case
	write:    proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
}

// Releases the document once. True unless a checked release reports failure.
@(private)
release_document :: proc(host: Host, doc: ^Doc) -> bool {
	if host.release != nil {
		return host.release(host.ctx, doc)
	}
	host.close(host.ctx, doc)
	return true
}

@(private)
finish :: proc(w: ^Writer) -> Render_Status {
	if w.oom {
		return .No_Memory
	}
	if w.over {
		return .Native_Failed // the bound of design 8.3 was exceeded: an internal fault, exit 1
	}
	return .Ok
}

@(private)
render_info :: proc(w: ^Writer, m: ^Machine, facts: Doc_Facts) -> Render_Status {
	if facts.major < 0 || facts.major > 99 || facts.minor < 0 || facts.minor > 99 {
		return .Native_Failed
	}
	w_str(w, `{"schema":"noko.pdf.info/1","pageCount":`)
	w_u64(w, u64(m.page_count))
	w_str(w, `,"version":"`)
	w_u64(w, u64(facts.major))
	w_byte(w, '.')
	w_u64(w, u64(facts.minor))
	w_str(w, "\"}\n")
	return finish(w)
}

@(private)
render_pages :: proc(w: ^Writer, m: ^Machine, host: Host, doc: Doc) -> Render_Status {
	w_str(w, `{"schema":"noko.pdf.pages/1","pageCount":`)
	w_u64(w, u64(m.page_count))
	w_str(w, `,"selected":`)
	w_u64(w, u64(m.selected))
	w_str(w, `,"pages":[`)
	for k in 0 ..< m.selected {
		page, ok := selected_page(m.resolved, k)
		if !ok {
			return .Native_Failed
		}
		crop, media, angle, got := host.geometry(host.ctx, doc, page)
		if !got {
			return .Native_Failed
		}
		g, usable := page_geometry(crop, media, angle)
		if !usable {
			return .Geometry_Invalid
		}
		if k > 0 {
			w_byte(w, ',')
		}
		w_str(w, `{"page":`)
		w_u64(w, u64(page))
		w_str(w, `,"width":`)
		w_milli(w, g.width_milli)
		w_str(w, `,"height":`)
		w_milli(w, g.height_milli)
		w_str(w, `,"rotation":`)
		w_u64(w, u64(g.rotation))
		w_byte(w, '}')
		if !writer_ok(w) {
			break
		}
	}
	w_str(w, "]}\n")
	return finish(w)
}

@(private)
Page_Text :: struct {
	page:      u32,
	bytes:     int,
	truncated: bool,
}

// Pass 1 collects bounded UTF-8 per page into `raw`; pass 2 writes the line.
// The text before the page array (`textBytes`, `truncated`) needs pass 1 first.
@(private)
render_text :: proc(
	w: ^Writer,
	m: ^Machine,
	req: Request,
	host: Host,
	doc: Doc,
	a: mem.Allocator,
) -> Render_Status {
	raw := make([dynamic]u8, 0, 0, a)
	defer delete(raw)
	pages := make([dynamic]Page_Text, 0, 0, a)
	defer delete(pages)

	room := req.max_text_bytes
	text_bytes: u64 = 0
	truncated_any := false
	for k in 0 ..< m.selected {
		page, ok := selected_page(m.resolved, k)
		if !ok {
			return .Native_Failed
		}
		u := host.text(host.ctx, doc, page, room + 2, a)
		defer if u.units != nil {
			delete(u.units, a)
		}
		switch u.status {
		case .Ok:
		case .Missing:
			return .Native_Failed
		case .No_Memory:
			return .No_Memory
		}
		if u64(len(u.units)) > u.total_units {
			return .Native_Failed
		}
		need := int(min(room, u64(3 * len(u.units))))
		start := len(raw)
		if need > 0 {
			if resize(&raw, start + need) != nil {
				return .No_Memory
			}
		}
		n, _, cut := take_utf8(u.units, room, raw[start:start + need])
		_ = resize(&raw, start + n) // shrinking never allocates
		truncated := cut || u.total_units > u64(len(u.units))
		if _, err := append(&pages, Page_Text{page = page, bytes = n, truncated = truncated}); err != nil {
			return .No_Memory
		}
		room -= u64(n)
		text_bytes += u64(n)
		if truncated {
			truncated_any = true
			break
		}
	}

	w_str(w, `{"schema":"noko.pdf.text/1","pageCount":`)
	w_u64(w, u64(m.page_count))
	w_str(w, `,"selected":`)
	w_u64(w, u64(m.selected))
	w_str(w, `,"maxTextBytes":`)
	w_u64(w, req.max_text_bytes)
	w_str(w, `,"textBytes":`)
	w_u64(w, text_bytes)
	w_str(w, `,"truncated":`)
	w_str(w, "true" if truncated_any else "false")
	w_str(w, `,"pages":[`)
	offset := 0
	for p, i in pages {
		if i > 0 {
			w_byte(w, ',')
		}
		w_str(w, `{"page":`)
		w_u64(w, u64(p.page))
		w_str(w, `,"bytes":`)
		w_u64(w, u64(p.bytes))
		w_str(w, `,"truncated":`)
		w_str(w, "true" if p.truncated else "false")
		w_str(w, `,"text":"`)
		w_escaped(w, raw[offset:offset + p.bytes])
		w_str(w, "\"}")
		offset += p.bytes
		if !writer_ok(w) {
			break
		}
	}
	w_str(w, "]}\n")
	return finish(w)
}

@(private)
render :: proc(
	w: ^Writer,
	m: ^Machine,
	req: Request,
	facts: Doc_Facts,
	host: Host,
	doc: Doc,
	a: mem.Allocator,
) -> Render_Status {
	switch req.command {
	case .Info:
		return render_info(w, m, facts)
	case .Pages:
		return render_pages(w, m, host, doc)
	case .Text:
		return render_text(w, m, req, host, doc, a)
	case .Outline, .None: // outline sizes its own writer in run_outline
	}
	return .Native_Failed
}

execute :: proc(tail: []string, host: Host, a: mem.Allocator) -> int {
	m := machine_init()
	items: [PDF_ITEMS]cliargs.Item
	d := decide(tail, items[:])
	_ = machine_decide(&m, d)

	w: Writer
	defer writer_destroy(&w)

	if m.phase == .Need_Input {
		snap := host.snapshot(host.ctx, d.request.path, a)
		_ = machine_snapshot(&m, snap.status, u64(len(snap.bytes)), has_pdf_header(snap.bytes))
		if m.phase == .Loaded {
			doc, facts := host.load(host.ctx, snap.bytes, d.request.command == .Text)
			release_snapshot(snap, a) // exactly once, before any page call
			_ = machine_loaded(&m, facts.status, facts.page_count)
			have_doc := facts.status == .Ok
			if m.phase == .Ready {
				status := Render_Status.No_Memory
				if d.request.command == .Outline {
					status = run_outline(&w, &m, host, doc, a)
				} else if writer_init(&w, output_limit(d.request.command, m.selected, d.request.max_text_bytes), a) {
					status = render(&w, &m, d.request, facts, host, doc, a)
				}
				// Released before the result is judged, so that a failed release
				// still refuses it. An earlier failure is kept.
				if have_doc {
					have_doc = false
					if !release_document(host, &doc) && status == .Ok {
						status = .Native_Failed
					}
				}
				// A failed render leaves m.stdout at None: the buffer is never written.
				_ = machine_rendered(&m, status)
			}
			if have_doc {
				_ = release_document(host, &doc) // the run already failed
			}
		} else if snap.status == .Ok {
			release_snapshot(snap, a)
		}
	}

	// Report. Nothing was written before the decision became final.
	stdout_ok := true
	switch m.stdout {
	case .None:
	case .Help:
		stdout_ok = host.write(host.ctx, .Out, HELP_TEXT)
	case .Result:
		stdout_ok = host.write(host.ctx, .Out, string(w.buf[:]))
	}
	_ = machine_written(&m, stdout_ok)

	if exit_code(m.stop) != 0 {
		dbuf: [512]u8
		if usage_stop(m.stop) {
			_ = host.write(host.ctx, .Err, render_usage(dbuf[:], d))
		} else {
			_ = host.write(host.ctx, .Err, render_error(dbuf[:], m.stop))
		}
	}

	code, done := machine_exit(&m)
	if !done {
		return 1
	}
	return code
}
