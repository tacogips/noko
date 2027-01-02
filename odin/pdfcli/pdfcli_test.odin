#+test
package pdfcli

// Package tests (design section 18.1). `execute` is driven through a scripted
// Host, so no process is started and no real file is read. Native tests build
// small synthetic PDFs from byte literals and call the Darwin layer directly.
// Nothing here uses the network, a provider, a credential or a real document.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "../cliargs"

// --- decide -------------------------------------------------------------------------

@(private = "file")
dec :: proc(tail: []string) -> Decision {
	items: [PDF_ITEMS]cliargs.Item
	return decide(tail, items[:])
}

@(private = "file")
expect_stop :: proc(t: ^testing.T, tail: []string, kind: Decision_Kind, stop: Stop, loc := #caller_location) {
	d := dec(tail)
	testing.expect_value(t, d.kind, kind, loc)
	testing.expect_value(t, d.stop, stop, loc)
}

@(test)
test_decide_valid :: proc(t: ^testing.T) {
	d := dec({"info", "/tmp/a.pdf"})
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.command, Command.Info)
	testing.expect_value(t, d.request.path, "/tmp/a.pdf")
	testing.expect(t, d.request.selection.all)
	testing.expect_value(t, d.request.max_text_bytes, u64(DEFAULT_TEXT_BYTES))

	p := dec({"pages", "--pages", "3,1", "f.pdf"})
	testing.expect_value(t, p.kind, Decision_Kind.Run)
	testing.expect_value(t, p.request.selection.count, u8(2))
	testing.expect_value(t, p.request.selection.items[0], Range{3, 3})
	testing.expect_value(t, p.request.selection.items[1], Range{1, 1})

	x := dec({"text", "--max-text-bytes=16777216", "--pages=2-", "--", "-odd.pdf"})
	testing.expect_value(t, x.kind, Decision_Kind.Run)
	testing.expect_value(t, x.request.path, "-odd.pdf")
	testing.expect_value(t, x.request.max_text_bytes, u64(16777216))
	testing.expect_value(t, x.request.selection.items[0], Range{2, 0})
}

@(test)
test_decide_rows :: proc(t: ^testing.T) {
	expect_stop(t, {}, .Usage, .Command_Required)
	expect_stop(t, {"--"}, .Usage, .Command_Required)
	expect_stop(t, {"merge", "a", "b"}, .Usage, .Unknown_Command)
	expect_stop(t, {"decrypt"}, .Usage, .Unknown_Command)
	expect_stop(t, {""}, .Usage, .Unknown_Command)
	expect_stop(t, {"info"}, .Usage, .File_Required)
	expect_stop(t, {"info", "a", "--", "b"}, .Usage, .File_Arity)
	expect_stop(t, {"info", "--", "a", "b"}, .Usage, .File_Arity)
	expect_stop(t, {"info", "a", "b"}, .Usage, .Syntax) // R2: Unexpected_Positional
	expect_stop(t, {"info", ""}, .Usage, .File_Invalid)
	expect_stop(t, {"info", "a\x00b"}, .Usage, .File_Invalid)
	expect_stop(t, {"info", "-"}, .Usage, .File_Stdin)
	long, _ := strings.repeat("a", MAX_PATH_BYTES + 1, context.temp_allocator)
	expect_stop(t, {"info", long}, .Usage, .File_Too_Long)
	ok_long, _ := strings.repeat("a", MAX_PATH_BYTES, context.temp_allocator)
	expect_stop(t, {"info", ok_long}, .Run, .None)
	expect_stop(t, {"info", "https://example.invalid/a.pdf"}, .Usage, .File_Url)
	expect_stop(t, {"info", "file:///tmp/a.pdf"}, .Usage, .File_Url)
	expect_stop(t, {"info", "a+b-c.d://x"}, .Usage, .File_Url)
	expect_stop(t, {"info", "./https://x"}, .Run, .None)
	expect_stop(t, {"info", "1http://x"}, .Run, .None)
	expect_stop(t, {"pages", "--pages", "0", "f"}, .Usage, .Pages_Invalid)
	expect_stop(t, {"pages", "--pages", "2,2", "f"}, .Usage, .Pages_Duplicate)
	expect_stop(t, {"text", "--max-text-bytes", "0", "f"}, .Usage, .Max_Text_Invalid)
	expect_stop(t, {"text", "--max-text-bytes", "16777217", "f"}, .Usage, .Max_Text_Invalid)
	// A file row beats a pages row; the scan beats every row.
	expect_stop(t, {"pages", "--pages", "0"}, .Usage, .File_Required)
	expect_stop(t, {"pages", "--pages", "0", "--bogus", "f"}, .Usage, .Syntax)
}

@(test)
test_decide_help_and_refused_options :: proc(t: ^testing.T) {
	expect_stop(t, {"--help"}, .Help, .Help)
	expect_stop(t, {"-h"}, .Help, .Help)
	expect_stop(t, {"info", "--help"}, .Help, .Help)
	expect_stop(t, {"text", "-h", "--pages", "1"}, .Help, .Help)
	expect_stop(t, {"pages", "--help", "--bogus"}, .Usage, .Syntax)
	expect_stop(t, {"merge", "--help"}, .Usage, .Unknown_Command)
	for opt in ([]string{
		"--output", "--output-dir", "--in-place", "--force", "--password-file", "--password-stdin",
		"--repair", "--pretty", "--version", "--remote=prod", "--all-remotes", "--timeout-ms",
	}) {
		expect_stop(t, {"info", opt, "x", "f"}, .Usage, .Syntax)
		expect_stop(t, {"text", opt, "x", "f"}, .Usage, .Syntax)
	}
	expect_stop(t, {"info", "--pages", "1", "f"}, .Usage, .Syntax)
	expect_stop(t, {"pages", "--max-text-bytes", "5", "f"}, .Usage, .Syntax)
	expect_stop(t, {"pages", "--pages", "1", "--pages", "2", "f"}, .Usage, .Syntax)
	expect_stop(t, {"pages", "--pages", "-1", "f"}, .Usage, .Syntax)
	expect_stop(t, {"pages", "--pages"}, .Usage, .Syntax)
	d := dec({"info", "--remote=prod", "f"})
	testing.expect_value(t, d.diag.code, cliargs.Code.Remote_Unsupported)
}

@(test)
test_argument_numbers :: proc(t: ^testing.T) {
	buf: [512]u8
	// R1/R2: K is the position after `noko`.
	d := dec({"info", "--bogus"})
	testing.expect(t, strings.contains(render_usage(buf[:], d), "(argument 3)"))
	d = dec({"--bogus"})
	testing.expect(t, strings.contains(render_usage(buf[:], d), "(argument 2)"))
	d = dec({"info", "a", "b"})
	testing.expect_value(t, d.diag.code, cliargs.Code.Unexpected_Positional)
	testing.expect(t, strings.contains(render_usage(buf[:], d), "(argument 4)"))
	d = dec({"pages", "--pages", "1", "--pages", "2"})
	text := render_usage(buf[:], d)
	testing.expect(t, strings.contains(text, "--pages"))
	testing.expect(t, strings.has_suffix(text, "noko: try 'noko pdf --help'\n"))
}

// --- pages --------------------------------------------------------------------------

@(test)
test_parse_pages_boundaries :: proc(t: ^testing.T) {
	good := []string{"1", "100000", "3,1", "2-", "5-,3", "1-3,5", "1-100000", "99999-100000", "7-7"}
	for s in good {
		_, stop := parse_pages(s)
		testing.expect_value(t, stop, Stop.None)
	}
	bad := []string{
		"", "0", "01", "100001", "1000000", "1,,2", ",1", "1,", "1-2-3", " 1", "1 ", "3-1", "-1", "-",
		"1..3", "+1", "a", "1;2", "0-3", "1-0", "1--2", "٣",
	}
	for s in bad {
		_, stop := parse_pages(s)
		testing.expect_value(t, stop, Stop.Pages_Invalid)
	}
	dups := []string{"2,2", "1-3,3", "5-,7", "1-3,2-", "3,1-3", "1-,1", "9-,100000"}
	for s in dups {
		_, stop := parse_pages(s)
		testing.expect_value(t, stop, Stop.Pages_Duplicate)
	}
	// Invalid beats duplicate: all items are checked for form first.
	_, mixed := parse_pages("2,2,01")
	testing.expect_value(t, mixed, Stop.Pages_Invalid)

	// 32 and 33 items, 512 and 513 bytes.
	b := strings.builder_make(context.temp_allocator)
	for k in 0 ..< 33 {
		if k > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, "%d", 2 * k + 1)
	}
	all33 := strings.to_string(b)
	_, s33 := parse_pages(all33)
	testing.expect_value(t, s33, Stop.Pages_Invalid)
	last_comma := strings.last_index_byte(all33, ',')
	sel32, s32 := parse_pages(all33[:last_comma])
	testing.expect_value(t, s32, Stop.None)
	testing.expect_value(t, sel32.count, u8(32))
	// 513 bytes is refused by length alone; no valid list can reach 512 bytes.
	over, _ := strings.repeat("1,", 257, context.temp_allocator)
	testing.expect_value(t, len(over), 514)
	_, s513 := parse_pages(over[:513])
	testing.expect_value(t, s513, Stop.Pages_Invalid)
	free_all(context.temp_allocator)
}

@(test)
test_resolve_and_selected_page :: proc(t: ^testing.T) {
	sel, _ := parse_pages("3,1")
	r, stop := resolve(sel, 4)
	testing.expect_value(t, stop, Stop.None)
	testing.expect_value(t, r.total, u32(2))
	p0, _ := selected_page(r, 0)
	p1, _ := selected_page(r, 1)
	_, past := selected_page(r, 2)
	testing.expect_value(t, p0, u32(3))
	testing.expect_value(t, p1, u32(1))
	testing.expect(t, !past)

	open, _ := parse_pages("2-")
	ro, so := resolve(open, 4)
	testing.expect_value(t, so, Stop.None)
	testing.expect_value(t, ro.total, u32(3))
	testing.expect_value(t, ro.items[0], Range{2, 4})

	_, oor := resolve(open, 1)
	testing.expect_value(t, oor, Stop.Page_Out_Of_Range)
	closed, _ := parse_pages("4-9")
	_, oor2 := resolve(closed, 4)
	testing.expect_value(t, oor2, Stop.Page_Out_Of_Range)

	// Default selection: 10 000 pages pass, 10 001 do not.
	all := Selection{all = true}
	ra, sa := resolve(all, 10_000)
	testing.expect_value(t, sa, Stop.None)
	testing.expect_value(t, ra.total, u32(10_000))
	_, big := resolve(all, 10_001)
	testing.expect_value(t, big, Stop.Selection_Too_Large)
	wide, _ := parse_pages("1-10000,10001")
	_, wide_stop := resolve(wide, 100_000)
	testing.expect_value(t, wide_stop, Stop.Selection_Too_Large)
}

// Independent split-based reference for the differential test.
@(private = "file")
Ref_Item :: struct {
	lo, hi: int, // hi == 0: open end
}

@(private = "file")
ref_num :: proc(w: string) -> (v: int, ok: bool) {
	if len(w) < 1 || len(w) > 6 || w[0] == '0' {
		return 0, false
	}
	for c in transmute([]u8)w {
		if c < '0' || c > '9' {
			return 0, false
		}
	}
	n, parsed := strconv.parse_int(w, 10)
	if !parsed || n < 1 || n > 100000 {
		return 0, false
	}
	return n, true
}

@(private = "file")
ref_pages :: proc(s: string) -> (items: [dynamic]Ref_Item, stop: Stop) {
	items = make([dynamic]Ref_Item, context.temp_allocator)
	if len(s) == 0 || len(s) > 512 {
		return items, .Pages_Invalid
	}
	parts, _ := strings.split(s, ",", context.temp_allocator)
	if len(parts) > 32 {
		return items, .Pages_Invalid
	}
	for part in parts {
		pieces, _ := strings.split(part, "-", context.temp_allocator)
		switch len(pieces) {
		case 1:
			n, ok := ref_num(pieces[0])
			if !ok {
				return items, .Pages_Invalid
			}
			append(&items, Ref_Item{n, n})
		case 2:
			lo, ok := ref_num(pieces[0])
			if !ok {
				return items, .Pages_Invalid
			}
			if pieces[1] == "" {
				append(&items, Ref_Item{lo, 0})
			} else {
				hi, ok2 := ref_num(pieces[1])
				if !ok2 || lo > hi {
					return items, .Pages_Invalid
				}
				append(&items, Ref_Item{lo, hi})
			}
		case:
			return items, .Pages_Invalid
		}
	}
	for a in 0 ..< len(items) {
		for b in a + 1 ..< len(items) {
			ea := items[a].hi if items[a].hi != 0 else 100000
			eb := items[b].hi if items[b].hi != 0 else 100000
			if items[a].lo <= eb && items[b].lo <= ea {
				return items, .Pages_Duplicate
			}
		}
	}
	return items, .None
}

@(test)
test_parse_pages_differential :: proc(t: ^testing.T) {
	alphabet := [5]u8{'1', '2', '0', '-', ','}
	buf: [7]u8
	checked := 0
	for length in 0 ..= 7 {
		total := 1
		for _ in 0 ..< length {
			total *= len(alphabet)
		}
		for code in 0 ..< total {
			c := code
			for k in 0 ..< length {
				buf[k] = alphabet[c % len(alphabet)]
				c /= len(alphabet)
			}
			spec := string(buf[:length])
			want_items, want_stop := ref_pages(spec)
			sel, got_stop := parse_pages(spec)
			if got_stop != want_stop {
				testing.expectf(t, false, "stop differs for spec #%d (length %d): %v vs %v", code, length, got_stop, want_stop)
				return
			}
			if got_stop == .None {
				ok := int(sel.count) == len(want_items)
				for k in 0 ..< min(int(sel.count), len(want_items)) {
					ok = ok && int(sel.items[k].first) == want_items[k].lo
					ok = ok && int(sel.items[k].last) == want_items[k].hi
				}
				if !ok {
					testing.expectf(t, false, "items differ for spec #%d (length %d)", code, length)
					return
				}
				// Resolution against small documents, pages walked one by one.
				for n in 1 ..= 3 {
					r, rs := resolve(sel, u32(n))
					want_oor := false
					for it in want_items {
						if it.lo > n || (it.hi != 0 && it.hi > n) {
							want_oor = true
						}
					}
					if (rs == .Page_Out_Of_Range) != want_oor {
						testing.expectf(t, false, "range differs for spec #%d n=%d", code, n)
						return
					}
					if rs == .None {
						k: u32 = 0
						for it in want_items {
							last := it.hi if it.hi != 0 else n
							for page in it.lo ..= last {
								got, has := selected_page(r, k)
								if !has || int(got) != page {
									testing.expectf(t, false, "page differs for spec #%d n=%d", code, n)
									return
								}
								k += 1
							}
						}
						if k != r.total {
							testing.expectf(t, false, "total differs for spec #%d n=%d", code, n)
							return
						}
					}
				}
			}
			checked += 1
			if checked % 2000 == 0 {
				free_all(context.temp_allocator)
			}
		}
		free_all(context.temp_allocator)
	}
	testing.expect(t, checked > 90_000)
}

@(test)
test_parse_text_limit :: proc(t: ^testing.T) {
	cases := []struct {
		s:  string,
		v:  u64,
		ok: bool,
	}{{"1", 1, true}, {"4096", 4096, true}, {"16777216", 16777216, true}, {"16777217", 0, false},
		{"0", 0, false}, {"01", 0, false}, {"1k", 0, false}, {"", 0, false}, {"-1", 0, false},
		{"123456789", 0, false}, {"99999999", 0, false}, {" 1", 0, false}}
	for c in cases {
		v, ok := parse_text_limit(c.s)
		testing.expect_value(t, ok, c.ok)
		if c.ok {
			testing.expect_value(t, v, c.v)
		}
	}
}

@(private = "file")
bytes_of :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(test)
test_has_pdf_header :: proc(t: ^testing.T) {
	testing.expect(t, has_pdf_header(bytes_of("%PDF-1.7\n")))
	testing.expect(t, !has_pdf_header(bytes_of("%PDF")))
	testing.expect(t, !has_pdf_header(nil))
	pad := make([]u8, 2048, context.temp_allocator)
	copy(pad[1023:], "%PDF-")
	testing.expect(t, has_pdf_header(pad))
	pad2 := make([]u8, 2048, context.temp_allocator)
	copy(pad2[1024:], "%PDF-")
	testing.expect(t, !has_pdf_header(pad2))
}

// --- utf ----------------------------------------------------------------------------

@(private = "file")
utf16_of :: proc(s: string, a: mem.Allocator) -> []u16 {
	out := make([dynamic]u16, a)
	for r in s {
		v := u32(r)
		if v >= 0x10000 {
			v -= 0x10000
			append(&out, u16(0xD800 + (v >> 10)), u16(0xDC00 + (v & 0x3FF)))
		} else {
			append(&out, u16(v))
		}
	}
	return out[:]
}

@(private = "file")
take :: proc(units: []u16, room: u64) -> (text: string, used: int, cut: bool) {
	dst := make([]u8, int(min(room, u64(3 * len(units)))), context.temp_allocator)
	n, u, c := take_utf8(units, room, dst)
	return string(dst[:n]), u, c
}

@(test)
test_take_utf8 :: proc(t: ^testing.T) {
	ascii := utf16_of("Noko", context.temp_allocator)
	s, used, cut := take(ascii, 100)
	testing.expect_value(t, s, "Noko")
	testing.expect_value(t, used, 4)
	testing.expect(t, !cut)

	for want, room in ([]string{"", "", "", "日", "日", "日", "日本"}) {
		jp := utf16_of("日本語", context.temp_allocator)
		got, _, got_cut := take(jp, u64(room))
		testing.expect_value(t, got, want)
		testing.expect_value(t, got_cut, true)
	}
	jp := utf16_of("日本語", context.temp_allocator)
	full, _, fcut := take(jp, 9)
	testing.expect_value(t, full, "日本語")
	testing.expect(t, !fcut)

	pair := utf16_of("a😀b", context.temp_allocator) // U+1F600 is a surrogate pair
	testing.expect_value(t, len(pair), 4)
	for want, room in ([]string{"", "a", "a", "a", "a", "a😀", "a😀b"}) {
		got, _, c := take(pair, u64(room))
		testing.expect_value(t, got, want)
		testing.expect_value(t, c, room < 6)
	}

	lone_hi := []u16{0xD800, 'x'}
	g1, _, _ := take(lone_hi, 10)
	testing.expect_value(t, g1, "\uFFFDx")
	lone_lo := []u16{0xDC00}
	g2, _, _ := take(lone_lo, 10)
	testing.expect_value(t, g2, "\uFFFD")
	trailing_hi := []u16{'a', 0xD83D}
	g3, _, _ := take(trailing_hi, 10)
	testing.expect_value(t, g3, "a\uFFFD")

	nul := []u16{0, 'a'}
	g4, _, _ := take(nul, 10)
	testing.expect_value(t, g4, "\x00a")

	// The room + 2 prefix property: the copy of room + 2 units gives the same
	// bytes as the whole string, and the cut is always reported.
	whole := utf16_of("Noko 2026 日本語 \U0001F600 end", context.temp_allocator)
	for room in 0 ..= 30 {
		w, _, wcut := take(whole, u64(room))
		pre := whole[:min(len(whole), room + 2)]
		p, _, pcut := take(pre, u64(room))
		testing.expect_value(t, p, w)
		if len(pre) < len(whole) {
			testing.expect(t, pcut)
		} else {
			testing.expect_value(t, pcut, wcut)
		}
	}
	free_all(context.temp_allocator)
}

// --- json ---------------------------------------------------------------------------

@(private = "file")
escaped :: proc(s: string) -> string {
	w: Writer
	_ = writer_init(&w, 1 << 16, context.temp_allocator)
	w_escaped(&w, transmute([]u8)s)
	return string(w.buf[:])
}

@(test)
test_json_escapes :: proc(t: ^testing.T) {
	testing.expect_value(t, escaped("a\"b\\c/d"), `a\"b\\c/d`)
	testing.expect_value(t, escaped("\b\f\n\r\t"), `\b\f\n\r\t`)
	testing.expect_value(t, escaped("\x00\x01\x1f\x7f"), `\u0000\u0001\u001f\u007f`)
	testing.expect_value(t, escaped("\u2028\u2029"), `\u2028\u2029`)
	testing.expect_value(t, escaped("日本語 é \U0001F600"), "日本語 é \U0001F600")
	// Other U+2xxx scalars and 0xE2 prefixes are untouched.
	testing.expect_value(t, escaped("\u2027\u202a"), "\u2027\u202a")
	// At most six times growth.
	ctl, _ := strings.repeat("\x01", 100, context.temp_allocator)
	testing.expect_value(t, len(escaped(ctl)), 600)
	free_all(context.temp_allocator)
}

@(private = "file")
milli_text :: proc(m: u64) -> string {
	w: Writer
	_ = writer_init(&w, 64, context.temp_allocator)
	w_milli(&w, m)
	return string(w.buf[:])
}

@(test)
test_json_milli :: proc(t: ^testing.T) {
	testing.expect_value(t, milli_text(1), "0.001")
	testing.expect_value(t, milli_text(999), "0.999")
	testing.expect_value(t, milli_text(1000), "1")
	testing.expect_value(t, milli_text(160000), "160")
	testing.expect_value(t, milli_text(595276), "595.276")
	testing.expect_value(t, milli_text(841890), "841.89")
	testing.expect_value(t, milli_text(100500), "100.5")
	testing.expect_value(t, milli_text(1_000_000_000), "1000000")
	free_all(context.temp_allocator)
}

@(test)
test_json_writer_bound :: proc(t: ^testing.T) {
	w: Writer
	testing.expect(t, writer_init(&w, 4, context.temp_allocator))
	w_str(&w, "abcd")
	testing.expect(t, writer_ok(&w))
	w_str(&w, "e")
	testing.expect(t, w.over)
	testing.expect(t, !writer_ok(&w))
	testing.expect_value(t, len(w.buf), 4)
	free_all(context.temp_allocator)
}

// --- geometry -----------------------------------------------------------------------

@(test)
test_page_geometry :: proc(t: ^testing.T) {
	media := Rect{0, 0, 220, 160}
	crop := Rect{20, 30, 160, 100}
	g, ok := page_geometry(crop, media, 0)
	testing.expect(t, ok)
	testing.expect_value(t, g, Geometry{160_000, 100_000, 0})
	g90, _ := page_geometry(crop, media, 90)
	testing.expect_value(t, g90, Geometry{100_000, 160_000, 90})
	g_neg, _ := page_geometry(crop, media, -90)
	testing.expect_value(t, g_neg.rotation, i32(270))
	g360, _ := page_geometry(crop, media, 360)
	testing.expect_value(t, g360.rotation, i32(0))
	g450, _ := page_geometry(crop, media, 450)
	testing.expect_value(t, g450.rotation, i32(90))
	_, odd := page_geometry(crop, media, 45)
	testing.expect(t, !odd)
	_, min_ok := page_geometry(crop, media, min(i32))
	testing.expect(t, !min_ok) // -2147483648 is not a multiple of 90

	// Crop outside the media box, unusable crop: the media box is used.
	outside, _ := page_geometry(Rect{500, 500, 10, 10}, media, 0)
	testing.expect_value(t, outside.width_milli, u64(220_000))
	nan_crop, _ := page_geometry(Rect{math.nan_f64(), 0, 10, 10}, media, 0)
	testing.expect_value(t, nan_crop.height_milli, u64(160_000))
	zero_crop, _ := page_geometry(Rect{0, 0, 0, 10}, media, 0)
	testing.expect_value(t, zero_crop.width_milli, u64(220_000))
	// Crop larger than media is limited to it.
	big_crop, _ := page_geometry(Rect{-10, -10, 1000, 1000}, media, 0)
	testing.expect_value(t, big_crop.width_milli, u64(220_000))

	// Unusable media, non-finite and out-of-bound sizes.
	_, m1 := page_geometry(crop, Rect{0, 0, 0, 160}, 0)
	testing.expect(t, !m1)
	_, m2 := page_geometry(crop, Rect{0, 0, math.inf_f64(1), 160}, 0)
	testing.expect(t, !m2)
	_, m3 := page_geometry(crop, Rect{0, 0, 1_000_000.0004, 10}, 0)
	testing.expect(t, !m3)
	edge, m4 := page_geometry(Rect{}, Rect{0, 0, 1_000_000, 1}, 0)
	testing.expect(t, m4)
	testing.expect_value(t, edge.width_milli, u64(1_000_000_000))
	_, m5 := page_geometry(Rect{}, Rect{0, 0, 0.0004, 10}, 0)
	testing.expect(t, !m5) // rounds to 0 milli
	rounded, m6 := page_geometry(Rect{}, Rect{0, 0, 595.2756, 841.8898}, 0)
	testing.expect(t, m6)
	testing.expect_value(t, rounded.width_milli, u64(595_276))
	testing.expect_value(t, rounded.height_milli, u64(841_890))
}

// --- machine ------------------------------------------------------------------------

@(private = "file")
run_decision :: proc(cmd: Command, sel: Selection, max_text: u64) -> Decision {
	return Decision{kind = .Run, command = cmd, request = Request{command = cmd, path = "f", selection = sel, max_text_bytes = max_text}}
}

@(test)
test_machine_forged_decisions :: proc(t: ^testing.T) {
	ok_sel := Selection{count = 1, items = {0 = Range{1, 3}}}
	forged := []Decision {
		run_decision(.None, Selection{all = true}, 1),
		run_decision(.Info, ok_sel, 1), // info with a selection
		run_decision(.Info, Selection{all = true, count = 1}, 1),
		run_decision(.Pages, Selection{}, 1), // zero items, not all
		run_decision(.Pages, Selection{all = true}, 0),
		run_decision(.Pages, Selection{all = true}, MAX_TEXT_BYTES + 1),
		run_decision(.Pages, Selection{count = 1, items = {0 = Range{0, 3}}}, 1), // first = 0
		run_decision(.Pages, Selection{count = 1, items = {0 = Range{5, 3}}}, 1), // first > last
		run_decision(.Pages, Selection{count = 2, items = {0 = Range{1, 3}, 1 = Range{3, 4}}}, 1), // overlap
		run_decision(.Pages, Selection{count = 1, items = {0 = Range{1, 100_001}}}, 1),
		run_decision(.Text, Selection{count = 33}, 1),
		{kind = .Usage, stop = .None},
		{kind = .Usage, stop = .Help},
		{kind = .Usage, stop = .Completed},
		{kind = .Usage, stop = .Open_Failed},
	}
	for d in forged {
		m := machine_init()
		testing.expect(t, machine_decide(&m, d))
		testing.expect_value(t, m.phase, Phase.Report)
		testing.expect_value(t, m.stop, Stop.Internal)
		testing.expect_value(t, m.opens, u8(0))
		code, done := machine_exit(&m)
		testing.expect(t, !done)
		testing.expect_value(t, code, 1)
		testing.expect(t, machine_written(&m, true))
		code, done = machine_exit(&m)
		testing.expect(t, done)
		testing.expect_value(t, code, 1)
	}
	// Accepted guard edges.
	for d in ([]Decision{
		run_decision(.Info, Selection{all = true}, 1),
		run_decision(.Pages, ok_sel, MAX_TEXT_BYTES),
		run_decision(.Text, Selection{count = 1, items = {0 = Range{100_000, 0}}}, 5),
	}) {
		m := machine_init()
		testing.expect(t, machine_decide(&m, d))
		testing.expect_value(t, m.phase, Phase.Need_Input)
	}
}

@(test)
test_machine_usage_reaches_done :: proc(t: ^testing.T) {
	// R3: machine_written runs in every Report, so a usage stop exits 2.
	for stop in ([]Stop{.Command_Required, .Unknown_Command, .Syntax, .File_Required, .File_Arity, .File_Invalid,
		.File_Stdin, .File_Too_Long, .File_Url, .Pages_Invalid, .Pages_Duplicate, .Max_Text_Invalid}) {
		m := machine_init()
		_ = machine_decide(&m, Decision{kind = .Usage, stop = stop})
		testing.expect_value(t, m.opens, u8(0))
		testing.expect(t, machine_written(&m, true))
		code, done := machine_exit(&m)
		testing.expect(t, done)
		testing.expect_value(t, code, 2)
		testing.expect_value(t, m.publications, u8(0))
	}
	m := machine_init()
	_ = machine_decide(&m, Decision{kind = .Help, stop = .Help})
	testing.expect_value(t, m.stdout, Stdout_Kind.Help)
	testing.expect(t, machine_written(&m, false))
	code, _ := machine_exit(&m)
	testing.expect_value(t, code, 1) // output failure beats help
	testing.expect_value(t, m.stop, Stop.Output_Failed)
	testing.expect_value(t, m.publications, u8(1))
}

@(test)
test_machine_rows :: proc(t: ^testing.T) {
	start :: proc(cmd: Command, sel: Selection) -> Machine {
		m := machine_init()
		_ = machine_decide(&m, run_decision(cmd, sel, 1))
		return m
	}
	snaps := []struct {
		st:   Snapshot_Status,
		stop: Stop,
	}{{.Open_Failed, .Open_Failed}, {.Not_Regular, .Not_Regular}, {.Empty, .Input_Empty}, {.Too_Large, .Input_Too_Large},
		{.No_Memory, .No_Memory}, {.Read_Failed, .Read_Failed}, {.Changed, .Input_Changed}}
	for c in snaps {
		m := start(.Info, Selection{all = true})
		testing.expect(t, machine_snapshot(&m, c.st, 0, false))
		testing.expect_value(t, m.stop, c.stop)
		testing.expect_value(t, m.opens, u8(1))
		testing.expect_value(t, m.loads, u8(0))
	}
	m := start(.Info, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, 10, false)
	testing.expect_value(t, m.stop, Stop.Invalid_Pdf)
	m = start(.Info, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, 0, true)
	testing.expect_value(t, m.stop, Stop.Internal)
	m = start(.Info, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, MAX_INPUT_BYTES + 1, true)
	testing.expect_value(t, m.stop, Stop.Internal)
	m = start(.Info, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, MAX_INPUT_BYTES, true)
	testing.expect_value(t, m.phase, Phase.Loaded)

	loads := []struct {
		st:    Load_Status,
		pages: u64,
		stop:  Stop,
	}{{.Invalid, 0, .Invalid_Pdf}, {.Encrypted, 0, .Encrypted}, {.No_Memory, 0, .No_Memory},
		{.Ok, 0, .Invalid_Pdf}, {.Ok, MAX_DOC_PAGES + 1, .Too_Many_Pages}}
	for c in loads {
		m = start(.Info, Selection{all = true})
		_ = machine_snapshot(&m, .Ok, 10, true)
		testing.expect(t, machine_loaded(&m, c.st, c.pages))
		testing.expect_value(t, m.stop, c.stop)
		testing.expect_value(t, m.loads, u8(1))
		testing.expect_value(t, m.stdout, Stdout_Kind.None)
	}
	// Selection stops come from resolve.
	m = start(.Pages, Selection{count = 1, items = {0 = Range{9, 9}}})
	_ = machine_snapshot(&m, .Ok, 10, true)
	_ = machine_loaded(&m, .Ok, 4)
	testing.expect_value(t, m.stop, Stop.Page_Out_Of_Range)
	m = start(.Pages, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, 10, true)
	_ = machine_loaded(&m, .Ok, 10_001)
	testing.expect_value(t, m.stop, Stop.Selection_Too_Large)
	m = start(.Text, Selection{all = true})
	_ = machine_snapshot(&m, .Ok, 10, true)
	_ = machine_loaded(&m, .Ok, 10_000)
	testing.expect_value(t, m.phase, Phase.Ready)
	testing.expect_value(t, m.selected, u32(10_000))
	for c in ([]struct {
			st:   Render_Status,
			stop: Stop,
		}{{.Geometry_Invalid, .Geometry_Invalid}, {.Native_Failed, .Native_Failed}, {.No_Memory, .No_Memory}}) {
		mm := m
		testing.expect(t, machine_rendered(&mm, c.st))
		testing.expect_value(t, mm.stop, c.stop)
		testing.expect_value(t, mm.stdout, Stdout_Kind.None)
	}
	testing.expect(t, machine_rendered(&m, .Ok))
	testing.expect_value(t, m.stdout, Stdout_Kind.Result)
	testing.expect(t, machine_written(&m, true))
	code, done := machine_exit(&m)
	testing.expect(t, done)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, m.publications, u8(1))
}

@(test)
test_machine_refusals :: proc(t: ^testing.T) {
	m := machine_init()
	testing.expect(t, !machine_snapshot(&m, .Ok, 10, true))
	testing.expect(t, !machine_loaded(&m, .Ok, 10))
	testing.expect(t, !machine_rendered(&m, .Ok))
	testing.expect(t, !machine_written(&m, true))
	testing.expect_value(t, m.faults, u8(4))
	testing.expect_value(t, m.phase, Phase.Start)
	testing.expect_value(t, m.opens + m.loads + m.publications, u8(0))
	_ = machine_decide(&m, run_decision(.Info, Selection{all = true}, 1))
	testing.expect(t, !machine_decide(&m, run_decision(.Info, Selection{all = true}, 1)))
	testing.expect_value(t, m.faults, u8(5))
	// faults saturate at 255 and nothing else moves.
	for _ in 0 ..< 400 {
		_ = machine_written(&m, true)
	}
	testing.expect_value(t, m.faults, u8(255))
	testing.expect_value(t, m.phase, Phase.Need_Input)
	testing.expect_value(t, m.opens, u8(0))
}

@(test)
test_exit_table :: proc(t: ^testing.T) {
	for s in Stop {
		code := exit_code(s)
		testing.expect(t, code >= 0 && code <= 7)
		testing.expect_value(t, code == 0, s == .Help || s == .Completed)
		testing.expect_value(t, code == 6, s == .Encrypted)
		if usage_stop(s) {
			testing.expect_value(t, code, 2)
		}
		testing.expect(t, len(stop_message(s)) > 0)
	}
}

// --- scripted host ------------------------------------------------------------------

@(private = "file")
Geo :: struct {
	crop, media: Rect,
	angle:       i32,
}

@(private = "file")
Script :: struct {
	track:             ^mem.Tracking_Allocator,
	snap_status:       Snapshot_Status,
	snap_len:          int,
	snap_header:       bool,
	snap_backed:       bool, // allocate size + 1 and return a shorter view
	load_status:       Load_Status,
	pages:             u64,
	major, minor:      i32,
	geos:              [5]Geo, // by one-based page
	unit_buf:          [5][64]u16,
	unit_len:          [5]int,
	units_total:       [5]u64, // when nonzero, reported total_units
	geo_fail_page:     u32,
	text_missing_page: u32,
	text_nomem_page:   u32,
	out_fail:          bool,
	events:            [32]string,
	n_events:          int,
	closes:            int,
	snap_ptr:          rawptr,
	snap_live_at_page: bool,
	doc_live:          bool,
	doc_live_at_write: bool,
	out, err:          [dynamic]u8,
}

@(private = "file")
log :: proc(s: ^Script, what: string) {
	if s.n_events < len(s.events) {
		s.events[s.n_events] = what
		s.n_events += 1
	}
}

@(private = "file")
s_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	s := (^Script)(ctx)
	log(s, "snapshot")
	if s.snap_status != .Ok {
		return Snapshot{status = s.snap_status}
	}
	if s.snap_backed {
		buf, err := make([]u8, s.snap_len + 1, a)
		if err != nil {
			return Snapshot{status = .No_Memory}
		}
		if s.snap_header {
			copy(buf, "%PDF-1.7\n")
		}
		s.snap_ptr = raw_data(buf)
		return Snapshot{status = .Ok, bytes = buf[:s.snap_len], backing = buf}
	}
	buf, err := make([]u8, s.snap_len, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	if s.snap_header {
		copy(buf, "%PDF-1.7\n")
	}
	s.snap_ptr = raw_data(buf)
	return Snapshot{status = .Ok, bytes = buf}
}

@(private = "file")
snap_live :: proc(s: ^Script) -> bool {
	return s.track != nil && s.snap_ptr != nil && s.snap_ptr in s.track.allocation_map
}

@(private = "file")
s_load :: proc(ctx: rawptr, bytes: []u8, want_text: bool) -> (Doc, Doc_Facts) {
	s := (^Script)(ctx)
	log(s, "load_text" if want_text else "load")
	if s.load_status != .Ok {
		return {}, Doc_Facts{status = s.load_status}
	}
	s.doc_live = true
	return Doc{data = rawptr(uintptr(1)), cg = rawptr(uintptr(1))},
		Doc_Facts{status = .Ok, page_count = s.pages, major = s.major, minor = s.minor}
}

@(private = "file")
s_geometry :: proc(ctx: rawptr, doc: Doc, page: u32) -> (crop, media: Rect, angle: i32, ok: bool) {
	s := (^Script)(ctx)
	log(s, "geometry")
	if snap_live(s) {
		s.snap_live_at_page = true
	}
	if page == s.geo_fail_page || page < 1 || page > 4 {
		return {}, {}, 0, false
	}
	g := s.geos[page]
	return g.crop, g.media, g.angle, true
}

@(private = "file")
s_text :: proc(ctx: rawptr, doc: Doc, page: u32, max_units: u64, a: mem.Allocator) -> Page_Units {
	s := (^Script)(ctx)
	log(s, "text")
	if snap_live(s) {
		s.snap_live_at_page = true
	}
	if page == s.text_missing_page || page < 1 || page > 4 {
		return Page_Units{status = .Missing}
	}
	if page == s.text_nomem_page {
		return Page_Units{status = .No_Memory}
	}
	n := s.unit_len[page]
	if n == 0 {
		return Page_Units{status = .Ok}
	}
	take := min(u64(n), max_units)
	buf, err := make([]u16, int(take), a)
	if err != nil {
		return Page_Units{status = .No_Memory}
	}
	copy(buf, s.unit_buf[page][:take])
	total := s.units_total[page] if s.units_total[page] != 0 else u64(n)
	return Page_Units{status = .Ok, units = buf, total_units = total}
}

@(private = "file")
s_close :: proc(ctx: rawptr, doc: ^Doc) {
	s := (^Script)(ctx)
	log(s, "close")
	s.closes += 1
	s.doc_live = false
	doc^ = {}
}

@(private = "file")
s_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^Script)(ctx)
	if stream == .Out {
		log(s, "write_out")
		s.doc_live_at_write ||= s.doc_live
		if s.out_fail {
			return false
		}
		append(&s.out, ..transmute([]u8)data)
	} else {
		log(s, "write_err")
		append(&s.err, ..transmute([]u8)data)
	}
	return true
}

@(private = "file")
set_text :: proc(s: ^Script, page: int, text: string) {
	n := 0
	for r in text {
		v := u32(r)
		if v >= 0x10000 {
			v -= 0x10000
			s.unit_buf[page][n] = u16(0xD800 + (v >> 10))
			s.unit_buf[page][n + 1] = u16(0xDC00 + (v & 0x3FF))
			n += 2
		} else {
			s.unit_buf[page][n] = u16(v)
			n += 1
		}
	}
	s.unit_len[page] = n
}

@(private = "file")
fixture :: proc(track: ^mem.Tracking_Allocator) -> Script {
	s := Script {
		track       = track,
		snap_status = .Ok,
		snap_len    = 2000,
		snap_header = true,
		snap_backed = true,
		load_status = .Ok,
		pages       = 4,
		major       = 1,
		minor       = 7,
	}
	s.out = make([dynamic]u8, context.allocator)
	s.err = make([dynamic]u8, context.allocator)
	media := Rect{0, 0, 220, 160}
	crop := Rect{20, 30, 160, 100}
	s.geos[1] = Geo{crop, media, 0}
	s.geos[2] = Geo{crop, media, 90}
	s.geos[3] = Geo{crop, media, 180}
	s.geos[4] = Geo{crop, media, 270}
	set_text(&s, 1, "Noko 2026\n日本語 \"q\"")
	set_text(&s, 4, "x")
	return s
}

@(private = "file")
destroy_script :: proc(s: ^Script) {
	delete(s.out)
	delete(s.err)
}

@(private = "file")
run :: proc(s: ^Script, tail: []string, a: mem.Allocator) -> int {
	host := Host {
		ctx      = s,
		snapshot = s_snapshot,
		load     = s_load,
		geometry = s_geometry,
		text     = s_text,
		close    = s_close,
		write    = s_write,
	}
	return execute(tail, host, a)
}

@(private = "file")
events_are :: proc(s: ^Script, want: []string) -> bool {
	if s.n_events != len(want) {
		return false
	}
	for k in 0 ..< len(want) {
		if s.events[k] != want[k] {
			return false
		}
	}
	return true
}

@(private = "file")
Harness :: struct {
	track: mem.Tracking_Allocator,
}

@(private = "file")
harness_init :: proc(h: ^Harness) -> mem.Allocator {
	mem.tracking_allocator_init(&h.track, context.allocator)
	return mem.tracking_allocator(&h.track)
}

@(private = "file")
harness_clean :: proc(t: ^testing.T, h: ^Harness, loc := #caller_location) {
	testing.expect_value(t, len(h.track.allocation_map), 0, loc)
	testing.expect_value(t, len(h.track.bad_free_array), 0, loc)
	mem.tracking_allocator_destroy(&h.track)
}

@(test)
test_execute_info_golden :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	defer destroy_script(&s)
	code := run(&s, {"info", "/tmp/a.pdf"}, a)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, string(s.out[:]), `{"schema":"noko.pdf.info/1","pageCount":4,"version":"1.7"}` + "\n")
	testing.expect_value(t, len(s.err), 0)
	testing.expect(t, events_are(&s, {"snapshot", "load", "close", "write_out"}))
	testing.expect_value(t, s.closes, 1)
	testing.expect(t, !s.snap_live_at_page)
	testing.expect(t, !s.doc_live_at_write)
	harness_clean(t, &h)
}

@(test)
test_execute_pages_golden :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	defer destroy_script(&s)
	code := run(&s, {"pages", "--pages", "1-2", "f.pdf"}, a)
	testing.expect_value(t, code, 0)
	want := `{"schema":"noko.pdf.pages/1","pageCount":4,"selected":2,"pages":[` +
		`{"page":1,"width":160,"height":100,"rotation":0},{"page":2,"width":100,"height":160,"rotation":90}]}` + "\n"
	testing.expect_value(t, string(s.out[:]), want)
	testing.expect(t, events_are(&s, {"snapshot", "load", "geometry", "geometry", "close", "write_out"}))
	testing.expect(t, !s.snap_live_at_page) // freed before the first page call
	harness_clean(t, &h)

	// Written order, open end, and all pages with rotations 180 and 270.
	a = harness_init(&h)
	s2 := fixture(&h.track)
	defer destroy_script(&s2)
	testing.expect_value(t, run(&s2, {"pages", "--pages=4,3", "f.pdf"}, a), 0)
	testing.expect(t, strings.contains(string(s2.out[:]), `"pages":[{"page":4,"width":100,"height":160,"rotation":270},{"page":3,"width":160,"height":100,"rotation":180}]`))
	harness_clean(t, &h)
}

@(test)
test_execute_text_golden :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	defer destroy_script(&s)
	code := run(&s, {"text", "--pages", "1-3", "f.pdf"}, a)
	testing.expect_value(t, code, 0)
	want := `{"schema":"noko.pdf.text/1","pageCount":4,"selected":3,"maxTextBytes":1048576,"textBytes":23,"truncated":false,"pages":[` +
		`{"page":1,"bytes":23,"truncated":false,"text":"Noko 2026\n日本語 \"q\""},` +
		`{"page":2,"bytes":0,"truncated":false,"text":""},{"page":3,"bytes":0,"truncated":false,"text":""}]}` + "\n"
	testing.expect_value(t, string(s.out[:]), want)
	testing.expect(t, events_are(&s, {"snapshot", "load_text", "text", "text", "text", "close", "write_out"}))
	testing.expect(t, !s.snap_live_at_page)
	testing.expect(t, !strings.contains(string(s.out[:]), `\u65e5`)) // UTF-8, not \u escapes
	harness_clean(t, &h)
}

@(test)
test_execute_text_truncation :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	defer destroy_script(&s)
	code := run(&s, {"text", "--max-text-bytes", "4", "--pages", "1-3", "f.pdf"}, a)
	testing.expect_value(t, code, 0)
	want := `{"schema":"noko.pdf.text/1","pageCount":4,"selected":3,"maxTextBytes":4,"textBytes":4,"truncated":true,"pages":[` +
		`{"page":1,"bytes":4,"truncated":true,"text":"Noko"}]}` + "\n"
	testing.expect_value(t, string(s.out[:]), want)
	// Later pages are never asked for after the cut.
	testing.expect(t, events_are(&s, {"snapshot", "load_text", "text", "close", "write_out"}))
	harness_clean(t, &h)

	// Budget 1: the Japanese page cuts before its first 3-byte scalar.
	a = harness_init(&h)
	s2 := fixture(&h.track)
	defer destroy_script(&s2)
	set_text(&s2, 1, "日本語")
	testing.expect_value(t, run(&s2, {"text", "--max-text-bytes", "4", "--pages", "1", "f.pdf"}, a), 0)
	testing.expect(t, strings.contains(string(s2.out[:]), `"bytes":3,"truncated":true,"text":"日"`))
	harness_clean(t, &h)

	// A blank page with budget 3 spent: empty text is not a cut.
	a = harness_init(&h)
	s3 := fixture(&h.track)
	defer destroy_script(&s3)
	set_text(&s3, 1, "abc")
	testing.expect_value(t, run(&s3, {"text", "--max-text-bytes", "3", "--pages", "1-2", "f.pdf"}, a), 0)
	testing.expect(t, strings.contains(string(s3.out[:]), `"truncated":false,"pages":[{"page":1,"bytes":3,"truncated":false,"text":"abc"},{"page":2,"bytes":0,"truncated":false,"text":""}]`))
	harness_clean(t, &h)
}

@(test)
test_execute_help_and_usage_make_no_host_call :: proc(t: ^testing.T) {
	cases := [][]string{
		{"--help"}, {"-h"}, {"info", "--help"}, {"text", "--help"}, {}, {"merge"}, {"info"},
		{"info", "-"}, {"pages", "--pages", "2,2", "f"}, {"text", "--output", "x", "f"},
	}
	for tail, k in cases {
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		code := run(&s, tail, a)
		is_help := k < 4
		testing.expect_value(t, code, 0 if is_help else 2)
		for e in s.events[:s.n_events] {
			testing.expect(t, e == "write_out" || e == "write_err")
		}
		testing.expect_value(t, s.closes, 0)
		if is_help {
			testing.expect(t, strings.has_prefix(string(s.out[:]), "noko pdf:"))
			testing.expect_value(t, len(s.err), 0)
		} else {
			testing.expect_value(t, len(s.out), 0)
			testing.expect(t, strings.has_prefix(string(s.err[:]), "noko: usage: "))
			testing.expect(t, strings.has_suffix(string(s.err[:]), "noko: try 'noko pdf --help'\n"))
		}
		destroy_script(&s)
		harness_clean(t, &h)
	}
}

@(test)
test_execute_file_and_load_statuses :: proc(t: ^testing.T) {
	snaps := []struct {
		st:   Snapshot_Status,
		code: int,
	}{{.Open_Failed, 7}, {.Not_Regular, 3}, {.Empty, 4}, {.Too_Large, 5}, {.No_Memory, 1}, {.Read_Failed, 7}, {.Changed, 7}}
	for c in snaps {
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		s.snap_status = c.st
		testing.expect_value(t, run(&s, {"info", "/tmp/SYNTHETIC-PRIVATE-NAME.pdf"}, a), c.code)
		testing.expect_value(t, len(s.out), 0)
		testing.expect(t, events_are(&s, {"snapshot", "write_err"}))
		testing.expect(t, !strings.contains(string(s.err[:]), "SYNTHETIC"))
		testing.expect(t, !strings.contains(string(s.err[:]), "tmp"))
		destroy_script(&s)
		harness_clean(t, &h)
	}

	// R5: Ok without a header frees the buffer and never calls load.
	{
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		s.snap_header = false
		testing.expect_value(t, run(&s, {"info", "f"}, a), 4)
		testing.expect(t, events_are(&s, {"snapshot", "write_err"}))
		destroy_script(&s)
		harness_clean(t, &h) // leak check: the snapshot buffer was freed
	}
	// A synthetic fixture without `backing` is freed through `bytes`.
	{
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		s.snap_backed = false
		testing.expect_value(t, run(&s, {"info", "f"}, a), 0)
		destroy_script(&s)
		harness_clean(t, &h)
	}

	// load statuses never get a close; Ok statuses always get exactly one.
	loads := []struct {
		st:    Load_Status,
		pages: u64,
		code:  int,
		close: int,
	}{{.Invalid, 0, 4, 0}, {.Encrypted, 0, 6, 0}, {.No_Memory, 0, 1, 0}, {.Ok, 0, 4, 1}, {.Ok, 100_001, 5, 1}}
	for c in loads {
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		s.load_status = c.st
		s.pages = c.pages
		testing.expect_value(t, run(&s, {"text", "f"}, a), c.code)
		testing.expect_value(t, s.closes, c.close)
		testing.expect_value(t, len(s.out), 0)
		testing.expect(t, !s.snap_live_at_page)
		destroy_script(&s)
		harness_clean(t, &h)
	}
	// Out of range and too large selections close once and print nothing.
	for args in ([][]string{{"pages", "--pages", "5", "f"}, {"pages", "--pages", "4-9", "f"}}) {
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		testing.expect_value(t, run(&s, args, a), 2)
		testing.expect_value(t, s.closes, 1)
		testing.expect_value(t, len(s.out), 0)
		testing.expect(t, strings.contains(string(s.err[:]), "beyond the last page"))
		destroy_script(&s)
		harness_clean(t, &h)
	}
	{
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		s.pages = 10_001
		testing.expect_value(t, run(&s, {"pages", "f"}, a), 5)
		testing.expect_value(t, s.closes, 1)
		destroy_script(&s)
		harness_clean(t, &h)
	}
}

@(test)
test_execute_render_failures :: proc(t: ^testing.T) {
	failures := []struct {
		args:  []string,
		setup: proc(s: ^Script),
		code:  int,
	}{
		{{"pages", "f"}, proc(s: ^Script) {s.geo_fail_page = 2}, 1},
		{{"text", "f"}, proc(s: ^Script) {s.text_missing_page = 2}, 1},
		{{"text", "f"}, proc(s: ^Script) {s.text_nomem_page = 1}, 1},
		{{"pages", "f"}, proc(s: ^Script) {s.geos[3].media = Rect{0, 0, 0, 10}}, 4},
		{{"pages", "f"}, proc(s: ^Script) {s.geos[1].angle = 45}, 4},
	}
	for c in failures {
		h: Harness
		a := harness_init(&h)
		s := fixture(&h.track)
		c.setup(&s)
		testing.expect_value(t, run(&s, c.args, a), c.code)
		testing.expect_value(t, len(s.out), 0) // nothing partial reaches stdout
		testing.expect_value(t, s.closes, 1)
		testing.expect(t, !s.doc_live_at_write)
		destroy_script(&s)
		harness_clean(t, &h)
	}
}

@(test)
test_execute_output_failure :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	s.out_fail = true
	testing.expect_value(t, run(&s, {"info", "f"}, a), 1)
	testing.expect_value(t, strings.contains(string(s.err[:]), "writing the result failed"), true)
	destroy_script(&s)
	harness_clean(t, &h)

	a = harness_init(&h)
	s2 := fixture(&h.track)
	s2.out_fail = true
	testing.expect_value(t, run(&s2, {"--help"}, a), 1)
	destroy_script(&s2)
	harness_clean(t, &h)
}

@(test)
test_execute_privacy_of_diagnostics :: proc(t: ^testing.T) {
	// No argv byte or page text appears in any stderr line.
	h: Harness
	a := harness_init(&h)
	s := fixture(&h.track)
	set_text(&s, 1, "SYNTHETIC-PAGE-TEXT")
	s.load_status = .Invalid
	_ = run(&s, {"text", "--pages", "1", "/private/SYNTHETIC-ARG-MARKER.pdf"}, a)
	text := string(s.err[:])
	testing.expect(t, !strings.contains(text, "SYNTHETIC"))
	testing.expect(t, !strings.contains(text, "private"))
	destroy_script(&s)
	harness_clean(t, &h)
}

@(private = "file")
Fail_Alloc :: struct {
	inner:   mem.Allocator,
	fail_at: int,
	count:   int,
}

@(private = "file")
fail_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_execute_allocation_failure_at_every_site :: proc(t: ^testing.T) {
	commands := [][]string{{"info", "f"}, {"pages", "f"}, {"text", "--pages", "1-4", "f"}}
	for cmd in commands {
		failed_at_least_once := false
		for site in 1 ..= 60 {
			h: Harness
			tracked := harness_init(&h)
			f := Fail_Alloc{inner = tracked, fail_at = site}
			a := mem.Allocator{procedure = fail_proc, data = &f}
			s := fixture(&h.track)
			code := run(&s, cmd, a)
			if f.count < site {
				// Fewer allocation sites than `site`: a normal run.
				testing.expect_value(t, code, 0)
				destroy_script(&s)
				harness_clean(t, &h)
				break
			}
			failed_at_least_once = true
			testing.expect_value(t, code, 1)
			testing.expect_value(t, len(s.out), 0)
			testing.expect(t, strings.contains(string(s.err[:]), "out of memory"))
			testing.expect(t, s.closes <= 1)
			destroy_script(&s)
			harness_clean(t, &h)
		}
		testing.expect(t, failed_at_least_once)
	}
}

// An allocator that checks every free against the exact size it was given at
// allocation, as `mem_free_with_size` callers pass it (coordinator note on the
// size + 1 snapshot buffer).
@(private = "file")
Strict :: struct {
	inner:      mem.Allocator,
	sizes:      map[rawptr]int,
	mismatches: int,
}

@(private = "file")
strict_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := (^Strict)(data)
	#partial switch mode {
	case .Free:
		want, known := s.sizes[old_memory]
		if !known || want != old_size {
			s.mismatches += 1
		}
		delete_key(&s.sizes, old_memory)
	case .Alloc, .Alloc_Non_Zeroed:
		res, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil && res != nil {
			s.sizes[raw_data(res)] = size
		}
		return res, err
	case .Resize, .Resize_Non_Zeroed:
		if old_memory != nil {
			want, known := s.sizes[old_memory]
			if !known || want != old_size {
				s.mismatches += 1
			}
			delete_key(&s.sizes, old_memory)
		}
		res, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil && res != nil {
			s.sizes[raw_data(res)] = size
		}
		return res, err
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_execute_frees_exact_sizes :: proc(t: ^testing.T) {
	commands := [][]string{{"info", "f"}, {"pages", "f"}, {"text", "--pages", "1-4", "f"}, {"text", "--max-text-bytes", "4", "f"}}
	for backed in ([]bool{true, false}) {
		for cmd in commands {
			strict := Strict{inner = context.allocator}
			strict.sizes = make(map[rawptr]int)
			a := mem.Allocator{procedure = strict_proc, data = &strict}
			s := fixture(nil)
			s.snap_backed = backed
			testing.expect_value(t, run(&s, cmd, a), 0)
			testing.expect_value(t, strict.mismatches, 0)
			testing.expect_value(t, len(strict.sizes), 0)
			destroy_script(&s)
			delete(strict.sizes)
		}
	}
}

// --- native (Darwin) ----------------------------------------------------------------

// A two-page synthetic PDF: page 1 has a crop box, /Rotate 90 and Latin text,
// page 2 is blank. Offsets of the cross-reference table are computed here.
@(private = "file")
build_pdf :: proc(header: string, a: mem.Allocator) -> []u8 {
	content := "BT /F1 24 Tf 20 60 Td (Hello Noko) Tj ET"
	objects := [6]string {
		"<< /Type /Catalog /Pages 2 0 R >>",
		"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 220 160] /CropBox [20 30 180 130] /Rotate 90 /Resources << /Font << /F1 5 0 R >> >> /Contents 6 0 R >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
		"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
		"",
	}
	b := strings.builder_make(a)
	defer strings.builder_destroy(&b)
	offsets: [7]int
	strings.write_string(&b, header)
	for k in 0 ..< 6 {
		offsets[k + 1] = strings.builder_len(b)
		if k == 5 {
			fmt.sbprintf(&b, "6 0 obj\n<< /Length %d >>\nstream\n%s\nendstream\nendobj\n", len(content), content)
		} else {
			fmt.sbprintf(&b, "%d 0 obj\n%s\nendobj\n", k + 1, objects[k])
		}
	}
	xref := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n0 7\n0000000000 65535 f \n")
	for k in 1 ..= 6 {
		fmt.sbprintf(&b, "%010d 00000 n \n", offsets[k])
	}
	fmt.sbprintf(&b, "trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", xref)
	out := make([]u8, strings.builder_len(b), a)
	copy(out, strings.to_string(b))
	return out
}

@(test)
test_native_document :: proc(t: ^testing.T) {
	h: Harness
	a := harness_init(&h)
	pdf := build_pdf("%PDF-1.7\n", a)
	doc, facts := native_load(pdf, true)
	defer native_close(&doc)
	testing.expect_value(t, facts.status, Load_Status.Ok)
	testing.expect_value(t, facts.page_count, u64(2))
	testing.expect_value(t, facts.major, i32(1))
	testing.expect_value(t, facts.minor, i32(7))
	delete(pdf, a) // the snapshot may be freed as soon as load returned

	crop, media, angle, ok := native_geometry(doc, 1)
	testing.expect(t, ok)
	g, gok := page_geometry(crop, media, angle)
	testing.expect(t, gok)
	testing.expect_value(t, angle, i32(90))
	testing.expect_value(t, g.rotation, i32(90))
	testing.expect_value(t, g.width_milli, u64(100_000)) // 160 x 100 crop, turned
	testing.expect_value(t, g.height_milli, u64(160_000))
	crop2, media2, angle2, ok2 := native_geometry(doc, 2)
	g2, gok2 := page_geometry(crop2, media2, angle2)
	testing.expect(t, ok2 && gok2)
	testing.expect_value(t, g2.width_milli, u64(200_000))
	testing.expect_value(t, g2.height_milli, u64(100_000))
	_, _, _, past := native_geometry(doc, 3)
	testing.expect(t, !past)

	u1 := native_text(doc, 1, 100, a)
	testing.expect_value(t, u1.status, Text_Status.Ok)
	buf := make([]u8, 3 * len(u1.units), a)
	n, _, _ := take_utf8(u1.units, 1000, buf)
	testing.expect(t, strings.contains(string(buf[:n]), "Hello"))
	delete(buf, a)
	delete(u1.units, a)

	u2 := native_text(doc, 2, 100, a) // blank page
	testing.expect_value(t, u2.status, Text_Status.Ok)
	testing.expect_value(t, len(u2.units), 0)
	testing.expect_value(t, u2.total_units, u64(0))
	u3 := native_text(doc, 9, 100, a)
	testing.expect_value(t, u3.status, Text_Status.Missing)
	// A copy shorter than the page string reports the full length.
	u4 := native_text(doc, 1, 3, a)
	testing.expect_value(t, len(u4.units), 3)
	testing.expect(t, u4.total_units > 3)
	delete(u4.units, a)

	native_close(&doc)
	testing.expect(t, doc.cg == nil && doc.kit == nil && doc.data == nil && doc.provider == nil)
	native_close(&doc) // tolerates a zero handle
	harness_clean(t, &h)
}

@(test)
test_native_info_has_no_pdfkit :: proc(t: ^testing.T) {
	pdf := build_pdf("%PDF-1.4\n", context.temp_allocator)
	doc, facts := native_load(pdf, false)
	defer native_close(&doc)
	testing.expect_value(t, facts.status, Load_Status.Ok)
	testing.expect_value(t, facts.minor, i32(4))
	testing.expect(t, doc.kit == nil)
	u := native_text(doc, 1, 10, context.temp_allocator)
	testing.expect_value(t, u.status, Text_Status.Missing)
	free_all(context.temp_allocator)
}

@(test)
test_native_garbage :: proc(t: ^testing.T) {
	junk := make([]u8, 300, context.temp_allocator)
	copy(junk, "%PDF-1.7\n")
	for k in 9 ..< len(junk) {
		junk[k] = u8(65 + (k * 7) % 26)
	}
	doc, facts := native_load(junk, true)
	defer native_close(&doc)
	// CoreGraphics either refuses the document or reports no pages; the
	// machine turns both into Invalid_Pdf.
	testing.expect(t, facts.status == .Invalid || (facts.status == .Ok && facts.page_count == 0))
	if facts.status == .Invalid {
		testing.expect(t, doc.cg == nil && doc.data == nil && doc.provider == nil && doc.kit == nil)
	}
	empty, ef := native_load(nil, false)
	_ = empty
	testing.expect_value(t, ef.status, Load_Status.Invalid)
	free_all(context.temp_allocator)
}

// --- surface ------------------------------------------------------------------------

@(test)
test_native_surface_and_dependencies :: proc(t: ^testing.T) {
	native := #load("native_darwin.odin", string) + #load("../../vendor/odin-pdf/pdf.odin", string) + #load("../../vendor/odin-pdf/native_darwin.odin", string)
	// Only the public read-only calls of design 7.2 are bound.
	for forbidden in ([]string{
		"UnlockWithPassword", "unlockWithPassword", "writeToFile", "writeToURL", "dataRepresentation",
		"NSURL", "CGBitmapContext", "CGContextDrawPDFPage", "CGPDFScanner", "CGPDFContentStream",
		"CGPDFDocumentGetInfo", "CGPDFDocumentGetCatalog", "documentAttributes", "VNRecognize",
		"performSelector", "NSTask", "popen", "dlopen",
	}) {
		testing.expectf(t, !strings.contains(native, forbidden), "native layer binds %s", forbidden)
	}
	for required in ([]string{
		"CFDataCreate", "CGPDFDocumentCreateWithProvider", "CGPDFDocumentIsEncrypted", "CGPDFDocumentGetVersion",
		"CGPDFDocumentGetNumberOfPages", "CGPDFDocumentGetPage", "CGPDFPageGetBoxRect",
		"CGPDFPageGetRotationAngle", "initWithData:", "isLocked", "pageCount", "pageAtIndex:", "getCharacters:range:",
	}) {
		testing.expectf(t, strings.contains(native, required), "native layer lacks %s", required)
	}
	pure := [?]string {
		#load("types.odin", string), #load("select.odin", string), #load("decide.odin", string),
		#load("machine.odin", string), #load("utf.odin", string), #load("json.odin", string),
		#load("geometry.odin", string), #load("run.odin", string), #load("render.odin", string),
	}
	for src in pure {
		testing.expect(t, !strings.contains(src, "foreign import"))
		testing.expect(t, !strings.contains(src, "foreign "))
		testing.expect(t, !strings.contains(src, "objc_send"))
	}
	host := #load("host_darwin.odin", string)
	all := [?]string{native, host, pure[0], pure[1], pure[2], pure[3], pure[4], pure[5], pure[6], pure[7], pure[8]}
	for src in all {
		// Independent of aicli, the adapter and Miko; no process, thread or socket.
		testing.expect(t, !strings.contains(src, `"../aicli"`))
		testing.expect(t, !strings.contains(src, `"../adapter"`))
		testing.expect(t, !strings.contains(src, "vendor/miko"))
		testing.expect(t, !strings.contains(src, "core:thread"))
		testing.expect(t, !strings.contains(src, "core:net"))
		testing.expect(t, !strings.contains(src, "core:os"))
		testing.expect(t, !strings.contains(src, "execve"))
		testing.expect(t, !strings.contains(src, "fork"))
		testing.expect(t, !strings.contains(src, "socket"))
		testing.expect(t, !strings.contains(src, "getenv"))
	}
}

@(test)
test_scalar_boundary_matrix :: proc(t: ^testing.T) {
 inputs := [4][]u16{{0x41, 0xd83d, 0xde00, 0x65e5, 0x672c}, {0xd800}, {0xdc00}, {0xd800, 0x41}}
 outputs := [4]string{"\x41\xf0\x9f\x98\x80\xe6\x97\xa5\xe6\x9c\xac", "\xef\xbf\xbd", "\xef\xbf\xbd", "\xef\xbf\xbd\x41"}
 byte_ends := [4][4]int{{1, 5, 8, 11}, {3, 0, 0, 0}, {3, 0, 0, 0}, {3, 4, 0, 0}}
 unit_ends := [4][4]int{{1, 3, 4, 5}, {1, 0, 0, 0}, {1, 0, 0, 0}, {1, 2, 0, 0}}
 counts := [4]int{4, 1, 1, 2}
 for units, k in inputs {
  for capacity in 0..=12 {
   for r in 0..=13 {
    room := u64(r)
    if r == 13 { room = max(u64) }
    buf: [14]u8
    for &b in buf { b = 0xa5 }
    n, used, cut := take_utf8(units, room, buf[1:1+capacity])
    want_n, want_used := 0, 0
    for j in 0..<counts[k] {
     if byte_ends[k][j] <= capacity && u64(byte_ends[k][j]) <= room {
      want_n, want_used = byte_ends[k][j], unit_ends[k][j]
     }
    }
    testing.expect_value(t, n, want_n)
    testing.expect_value(t, used, want_used)
    testing.expect_value(t, cut, want_used < len(units))
    testing.expect_value(t, string(buf[1:1+n]), outputs[k][:want_n])
    testing.expect_value(t, buf[0], u8(0xa5))
    for i in 1+n..<len(buf) { testing.expect_value(t, buf[i], u8(0xa5)) }
   }
  }
 }
 dst: [1]u8
 n, used, cut := take_utf8(nil, 0, dst[:])
 testing.expect_value(t, n, 0)
 testing.expect_value(t, used, 0)
 testing.expect(t, !cut)
}

@(test)
test_execute_supplementary_prefix :: proc(t: ^testing.T) {
 for limit in ([]string{"5", "11"}) {
  h: Harness
  a := harness_init(&h)
  s := fixture(&h.track)
  set_text(&s, 1, "A\xf0\x9f\x98\x80\xe6\x97\xa5\xe6\x9c\xac")
  pages := "1-2"
  want := `{"schema":"noko.pdf.text/1","pageCount":4,"selected":2,"maxTextBytes":5,"textBytes":5,"truncated":true,"pages":[{"page":1,"bytes":5,"truncated":true,"text":"A😀"}]}` + "\n"
  if limit == "11" {
   pages = "1"
   want = `{"schema":"noko.pdf.text/1","pageCount":4,"selected":1,"maxTextBytes":11,"textBytes":11,"truncated":false,"pages":[{"page":1,"bytes":11,"truncated":false,"text":"A😀日本"}]}` + "\n"
  }
  testing.expect_value(t, run(&s, {"text", "--max-text-bytes", limit, "--pages", pages, "f.pdf"}, a), 0)
  testing.expect_value(t, string(s.out[:]), want)
  testing.expect_value(t, len(s.err), 0)
  testing.expect(t, events_are(&s, {"snapshot", "load_text", "text", "close", "write_out"}))
  harness_clean(t, &h)
  destroy_script(&s)
 }
}
