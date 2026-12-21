package pdfcli

// `noko pdf outline FILE` (impl-plans/noko-outline/design.md).
//
// The shared Document is borrowed once for pdf.outline. The library owns the
// parser, the traversal order, the depth, row, byte and work bounds and the
// destination resolution; nothing here re-reads the file or parses PDF syntax.
// This file maps the library result to the command contract:
//
//   - Outline_Status is mapped exhaustively (`outline_render_status`).
//   - Only Ok rows are trusted, and only after `outline_validate` has checked
//     every row against the independent bounds below.
//   - The result is released exactly once on every path, after the last read
//     of any borrowed title, and before the JSON line is published.
//
// Level is the structural depth (0 through 15, no renumbering). A page is the
// one-based page number or JSON null when the destination did not resolve.

import "core:mem"
import "core:unicode/utf8"
import pdf "../../vendor/odin-pdf"

// Everything the writer may need: the fixed head and tail, 64 bytes per row
// and six bytes for every raw title byte (the worst JSON escape).
outline_output_limit :: proc "contextless" (rows: int, title_bytes: u64) -> int {
	return 128 + 64 * rows + 6 * int(title_bytes)
}

// Total over the library statuses. Only .Ok permits rendering.
outline_render_status :: proc "contextless" (s: Outline_Status) -> Render_Status {
	switch s {
	case .Ok:
		return .Ok
	case .Invalid, .Overflow:
		return .Native_Failed
	case .No_Memory:
		return .No_Memory
	case .Entry_Limit, .Byte_Limit, .Work_Limit:
		return .Outline_Limit
	}
	return .Native_Failed
}

// Checks a result that claims Ok before any row is trusted. Remaining-budget
// subtraction never overflows. `title_bytes` is the sum of the raw title sizes.
outline_validate :: proc(items: []pdf.Outline_Item, page_count: u32) -> (title_bytes: u64, ok: bool) {
	if page_count < 1 || page_count > MAX_DOC_PAGES || len(items) > MAX_OUTLINE_ROWS {
		return 0, false
	}
	budget := u64(MAX_OUTLINE_TITLES)
	for it in items {
		n := u64(len(it.title))
		if n == 0 || n > budget {
			return 0, false
		}
		budget -= n
		if !utf8.valid_string(it.title) || it.depth > MAX_OUTLINE_LEVEL {
			return 0, false
		}
		if it.has_page {
			if it.page < 1 || it.page > page_count {
				return 0, false
			}
		} else if it.page != 0 {
			return 0, false
		}
	}
	return u64(MAX_OUTLINE_TITLES) - budget, true
}

// Rows are borrowed from the caller's result and copied into the writer.
@(private)
render_outline :: proc(w: ^Writer, page_count: u32, items: []pdf.Outline_Item) -> Render_Status {
	w_str(w, `{"schema":"noko.pdf.outline/1","pageCount":`)
	w_u64(w, u64(page_count))
	w_str(w, `,"items":[`)
	for it, k in items {
		if k > 0 {
			w_byte(w, ',')
		}
		w_str(w, `{"title":"`)
		w_escaped(w, transmute([]u8)it.title)
		w_str(w, `","level":`)
		w_u64(w, u64(it.depth))
		w_str(w, `,"page":`)
		if it.has_page {
			w_u64(w, u64(it.page))
		} else {
			w_str(w, "null")
		}
		w_byte(w, '}')
		if !writer_ok(w) {
			break
		}
	}
	w_str(w, "]}\n")
	return finish(w)
}

// One native call on the live document, one release of its result. The writer
// is created here because its bound depends on the validated rows.
@(private)
run_outline :: proc(w: ^Writer, m: ^Machine, host: Host, doc: Doc, a: mem.Allocator) -> Render_Status {
	if host.outline == nil {
		return .Native_Failed
	}
	result := host.outline(host.ctx, doc, a)
	defer pdf.release_outline(&result)
	if status := outline_render_status(result.status); status != .Ok {
		return status
	}
	title_bytes, ok := outline_validate(result.items, m.page_count)
	if !ok {
		return .Native_Failed
	}
	if !writer_init(w, outline_output_limit(len(result.items), title_bytes), a) {
		return .No_Memory
	}
	return render_outline(w, m.page_count, result.items)
}
