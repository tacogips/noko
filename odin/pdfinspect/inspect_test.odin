#+test
package pdfinspect

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// --- counters ---------------------------------------------------------------------------

// The same vectors are checked by the Lean examples in proofs/Inspection.lean.
@(test)
test_admit_vectors :: proc(t: ^testing.T) {
	MAXU :: max(u64)
	testing.expect(t, admit(0, 0, 0))
	testing.expect(t, admit(0, 5, 5))
	testing.expect(t, !admit(0, 6, 5))
	testing.expect(t, admit(5, 0, 5))
	testing.expect(t, !admit(6, 0, 5))
	testing.expect(t, admit(MAXU, 0, MAXU))
	testing.expect(t, !admit(MAXU, 1, MAXU))
	testing.expect(t, admit(0, MAXU, MAXU))
	testing.expect(t, !admit(1, MAXU, MAXU))
	testing.expect(t, !admit(2, MAXU - 1, MAXU - 2)) // would wrap if added first
	testing.expect(t, !admit(MAXU, MAXU, MAXU))
}

@(test)
test_spend_refusal_keeps_usage :: proc(t: ^testing.T) {
	used: u64 = 7
	testing.expect(t, spend(&used, 3, 10))
	testing.expect_value(t, used, u64(10))
	testing.expect(t, !spend(&used, 1, 10))
	testing.expect_value(t, used, u64(10))
	testing.expect(t, spend(&used, 0, 10))
	big: u64 = 1
	testing.expect(t, !spend(&big, max(u64), 10))
	testing.expect_value(t, big, u64(1))
}

@(test)
test_charge_stream_exact_and_one_over :: proc(t: ^testing.T) {
	b: Budget
	testing.expect_value(t, charge_stream(&b, MAX_STREAM, MAX_STREAM).status, Status.Ok)
	testing.expect_value(t, b.charge, u64(2 * MAX_STREAM))
	testing.expect_value(t, charge_stream(&b, MAX_STREAM, MAX_STREAM).status, Status.Ok)
	testing.expect_value(t, b.charge, u64(MAX_CHARGE))
	f := charge_stream(&b, 1, 0)
	testing.expect_value(t, f.status, Status.Limit)
	testing.expect_value(t, f.limit, Limit.Charge)
	testing.expect_value(t, b.charge, u64(MAX_CHARGE))
	c: Budget
	f = charge_stream(&c, MAX_STREAM + 1, 0)
	testing.expect_value(t, f.limit, Limit.Stream)
	f = charge_stream(&c, 0, MAX_STREAM + 1)
	testing.expect_value(t, f.limit, Limit.Stream)
	testing.expect_value(t, c.charge, u64(0))
	d := Budget{charge = MAX_CHARGE - 3}
	testing.expect_value(t, charge_stream(&d, 2, 2).limit, Limit.Charge)
	testing.expect_value(t, d.charge, u64(MAX_CHARGE - 3))
	testing.expect_value(t, charge_stream(&d, 1, 2).status, Status.Ok)
	testing.expect_value(t, d.charge, u64(MAX_CHARGE))
}

// --- inflate ------------------------------------------------------------------------------

@(test)
test_inflate_hello_and_cap :: proc(t: ^testing.T) {
	z := [13]u8{0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x06, 0x2c, 0x02, 0x15}
	out, st := inflate_zlib(z[:], 5, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Ok)
	testing.expect_value(t, string(out), "hello")
	delete(out)
	out, st = inflate_zlib(z[:], 4, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Over_Cap)
	testing.expect(t, out == nil)
	out, st = inflate_zlib(z[:], 0, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Over_Cap)
}

@(test)
test_inflate_refuses_damage :: proc(t: ^testing.T) {
	z := [13]u8{0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x06, 0x2c, 0x02, 0x15}
	_, st := inflate_zlib(z[:12], 100, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Bad_Data) // truncated
	bad := z
	bad[12] = 0x16
	_, st = inflate_zlib(bad[:], 100, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Bad_Data) // checksum
	extra: [14]u8
	copy(extra[:], z[:])
	_, st = inflate_zlib(extra[:], 100, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Bad_Data) // trailing byte
	dict := z
	dict[1] = 0xbb // FDICT set, header check kept valid
	_, st = inflate_zlib(dict[:], 100, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Bad_Data)
}

// A stored block never expands: five bytes of overhead then the data.
@(test)
test_inflate_stored_block :: proc(t: ^testing.T) {
	z := [16]u8{0x78, 0x01, 0x01, 0x03, 0x00, 0xfc, 0xff, 'a', 'b', 'c', 0, 0, 0, 0, 0, 0}
	// Adler-32 of "abc" is 0x024d0127.
	z[10], z[11], z[12], z[13] = 0x02, 0x4d, 0x01, 0x27
	out, st := inflate_zlib(z[:14], 3, context.allocator)
	testing.expect_value(t, st, Inflate_Status.Ok)
	testing.expect_value(t, string(out), "abc")
	delete(out)
}

// --- inspection ---------------------------------------------------------------------------

@(private = "file")
expect_refusal :: proc(t: ^testing.T, o: Basic, status: Status, finding: Finding, loc := #caller_location) {
	fx := build_basic(o)
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	testing.expect_value(t, f.status, status, loc)
	testing.expect_value(t, f.finding, finding, loc)
	testing.expect_value(t, ins.attachments == nil && ins.images == nil, true, loc) // no rows on failure
}

@(test)
test_inspect_minimal :: proc(t: ^testing.T) {
	fx := build_basic(basic_default())
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	defer release(&ins)
	testing.expect_value(t, f.status, Status.Ok)
	testing.expect_value(t, ins.pages, 1)
	testing.expect_value(t, len(ins.attachments), 0)
	testing.expect_value(t, len(ins.images), 0)
	testing.expect(t, b.tokens > 0 && b.charge == 6) // "q Q" counted on both sides
}

@(test)
test_inspect_inventory :: proc(t: ^testing.T) {
	o := basic_default()
	o.with_image = true
	o.with_att = true
	fx := build_basic(o)
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	defer release(&ins)
	testing.expect_value(t, f.status, Status.Ok)
	testing.expect_value(t, len(ins.attachments), 1)
	testing.expect_value(t, ins.attachments[0].name, "a.txt")
	testing.expect_value(t, ins.attachments[0].source, Source.Tree)
	testing.expect_value(t, ins.attachments[0].decoded, u64(5))
	testing.expect(t, !ins.attachments[0].has_subtype)
	testing.expect_value(t, len(ins.images), 1)
	img := ins.images[0]
	testing.expect_value(t, img.page, u32(1))
	testing.expect_value(t, img.width, u32(2))
	testing.expect_value(t, img.color, Color.Gray)
	testing.expect_value(t, img.decoded, u64(4))
	testing.expect_value(t, img.obj, u32(4))
	got, df := decode_row(fx.buf[:], img.enc_off, img.enc_len, img.flate, img.decoded, &b, context.allocator)
	testing.expect_value(t, df.status, Status.Ok)
	testing.expect_value(t, string(got), "\x01\x02\x03\x04")
	delete(got)
}

@(test)
test_inspect_flate_attachment_and_unicode_name :: proc(t: ^testing.T) {
	o := basic_default()
	o.with_att = true
	o.att_flate = true
	// UTF-16BE with BOM: "A" then U+1F600 as a surrogate pair.
	o.att_name = "<FEFF0041D83DDE00>"
	fx := build_basic(o)
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	defer release(&ins)
	testing.expect_value(t, f.status, Status.Ok)
	testing.expect_value(t, ins.attachments[0].name, "A\U0001F600")
	testing.expect(t, ins.attachments[0].flate)
	testing.expect_value(t, ins.attachments[0].enc_len, u64(13))
	testing.expect_value(t, ins.attachments[0].decoded, u64(5))
}

@(test)
test_inspect_refusals :: proc(t: ^testing.T) {
	o := basic_default()
	o.drift = 3 // the historical one byte drift is refused, never repaired
	expect_refusal(t, o, .Damaged, .Object_Gap)
	o = basic_default()
	o.gen_fix = 3
	expect_refusal(t, o, .Damaged, .Object_Header)
	o = basic_default()
	o.kids_self = true
	expect_refusal(t, o, .Damaged, .Page_Cycle)
	o = basic_default()
	o.count = 2
	expect_refusal(t, o, .Damaged, .Page_Count)
	o = basic_default()
	o.len_delta = 1
	expect_refusal(t, o, .Damaged, .Stream_Length)
	o = basic_default()
	o.content_extra = "/Filter /DCTDecode"
	expect_refusal(t, o, .Unsupported, .Unsupported_Filter)
	o = basic_default()
	o.trailer_extra = "/Prev 10"
	expect_refusal(t, o, .Damaged, .Revision)
	o = basic_default()
	o.with_image = true
	o.image_data = "\x01\x02\x03"
	expect_refusal(t, o, .Damaged, .Image_Length)
	o = basic_default()
	o.with_att = true
	o.att_name = "<FEFFD83D>" // lone high surrogate
	expect_refusal(t, o, .Damaged, .Text_String)
	o = basic_default()
	o.with_att = true
	o.att_params = "/Params << /Size 6 >>"
	expect_refusal(t, o, .Damaged, .Embedded_Size)
	o = basic_default()
	o.annot = "<< /Type /Annot /Subtype /Link /Rect [0 0 1 1] /A << /S /URI /URI (http://example.invalid/) >> >>"
	expect_refusal(t, o, .Unsupported, .Unsupported_Action)
}

@(test)
test_inspect_encrypted_is_refused_before_objects :: proc(t: ^testing.T) {
	o := basic_default()
	o.trailer_extra = "/Encrypt 8 0 R"
	fx := build_basic(o)
	defer delete(fx.buf)
	b: Budget
	_, f := inspect(fx.buf[:], &b, context.allocator)
	testing.expect_value(t, f.status, Status.Encrypted)
}

@(test)
test_inspect_truncated_and_empty :: proc(t: ^testing.T) {
	fx := build_basic(basic_default())
	defer delete(fx.buf)
	b: Budget
	_, f := inspect(fx.buf[:len(fx.buf) - 8], &b, context.allocator)
	testing.expect_value(t, f.status, Status.Damaged)
	_, f = inspect(nil, &b, context.allocator)
	testing.expect_value(t, f.status, Status.Damaged)
}

@(test)
test_inspect_token_limit_is_exact :: proc(t: ^testing.T) {
	fx := build_basic(basic_default())
	defer delete(fx.buf)
	b: Budget
	_, f := inspect(fx.buf[:], &b, context.allocator)
	testing.expect_value(t, f.status, Status.Ok)
	used := b.tokens
	a := Budget{}
	// Preload so that exactly `used` more tokens fit, then one fewer.
	a.tokens = MAX_TOKENS - used
	ins, f2 := inspect(fx.buf[:], &a, context.allocator)
	testing.expect_value(t, f2.status, Status.Ok)
	release(&ins)
	c := Budget{tokens = MAX_TOKENS - used + 1}
	_, f3 := inspect(fx.buf[:], &c, context.allocator)
	testing.expect_value(t, f3.status, Status.Limit)
	testing.expect_value(t, f3.limit, Limit.Tokens)
}

// --- allocation failure at every ownership transfer ---------------------------------------

@(private = "file")
inspect_once :: proc(user: rawptr, a: mem.Allocator) -> Run_Outcome {
	bytes := (^[]u8)(user)^
	b: Budget
	ins, f := inspect(bytes, &b, a)
	#partial switch f.status {
	case .Ok:
		release(&ins)
		return .Ok
	case .No_Memory:
		return .No_Memory if ins.attachments == nil && ins.images == nil else .Other
	}
	return .Other
}

@(test)
test_inspect_allocation_failures_leak_nothing :: proc(t: ^testing.T) {
	o := basic_default()
	o.with_image = true
	o.with_att = true
	o.att_flate = true
	fx := build_basic(o)
	defer delete(fx.buf)
	bytes := fx.buf[:]
	expect_swept(t, sweep(inspect_once, &bytes))
}

// --- rendered lines ------------------------------------------------------------------------

@(private = "file")
Render_Case :: struct {
	ins:    ^Inspection,
	render: int,
}

@(private = "file")
render_line :: proc(ins: Inspection, render: int, a: mem.Allocator) -> (line: []u8, f: Failure) {
	switch render {
	case 0:
		return render_validate(ins, a)
	case 1:
		return render_attachments(ins, a)
	case 2:
		return render_images(ins, a)
	}
	return render_files(ins, false, a)
}

@(private = "file")
render_once :: proc(user: rawptr, a: mem.Allocator) -> Run_Outcome {
	c := (^Render_Case)(user)
	line, f := render_line(c.ins^, c.render, a)
	#partial switch f.status {
	case .Ok:
		// delete frees exactly len(line): the strict allocator checks it.
		ok := len(line) > 0 && line[len(line) - 1] == '\n'
		delete(line, a)
		return .Ok if ok else .Other
	case .No_Memory:
		return .No_Memory if line == nil else .Other
	}
	return .Other
}

@(test)
test_rendered_lines_are_exact_allocations :: proc(t: ^testing.T) {
	o := basic_default()
	o.with_image = true
	o.with_att = true
	fx := build_basic(o)
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	testing.expect_value(t, f.status, Status.Ok)
	defer release(&ins)

	// Small lines and lines that outgrow the first 256 bytes.
	rows: [8]Attachment
	for &row, k in rows {
		row = ins.attachments[0]
		row.index = k
	}
	grown := ins
	grown.attachments = rows[:]
	for source in ([2]^Inspection{&ins, &grown}) {
		for render in 0 ..< 4 {
			c := Render_Case{ins = source, render = render}
			expect_swept(t, sweep(render_once, &c))
		}
	}
	long, lf := render_attachments(grown, context.allocator)
	testing.expect_value(t, lf.status, Status.Ok)
	testing.expect(t, len(long) > 256, "the grown case really grows")
	delete(long)

	one := ins
	one.pages = 1
	line, rf := render_validate(one, context.allocator)
	testing.expect_value(t, rf.status, Status.Ok)
	testing.expect_value(t, string(line), "{\"schema\":\"noko.pdf.validate/1\",\"valid\":true,\"findings\":[],\"pageCount\":1}\n")
	delete(line)

	// The cap is inclusive of the newline: one name fills it, one more is refused.
	row := [1]Attachment{ins.attachments[0]}
	row[0].name = ""
	capped := ins
	capped.attachments = row[:]
	empty, ef := render_attachments(capped, context.allocator)
	testing.expect_value(t, ef.status, Status.Ok)
	room := MAX_JSON - len(empty)
	delete(empty)
	name := make([]u8, room + 1, context.allocator)
	defer delete(name)
	for &ch in name {
		ch = 'n'
	}
	for extra in 0 ..< 2 {
		row[0].name = string(name[:room + extra])
		ta: Test_Alloc
		test_alloc_init(&ta)
		defer test_alloc_destroy(&ta)
		out, of := render_attachments(capped, test_allocator(&ta))
		if extra == 0 {
			testing.expect_value(t, of.status, Status.Ok)
			testing.expect_value(t, len(out), MAX_JSON)
			delete(out, test_allocator(&ta))
		} else {
			testing.expect_value(t, of.limit, Limit.Json)
			testing.expect(t, out == nil)
		}
		testing.expect_value(t, len(ta.live), 0)
		testing.expect_value(t, ta.bad, 0)
	}
}

// --- references nobody visits ---------------------------------------------------------------

@(test)
test_every_parsed_reference_is_checked :: proc(t: ^testing.T) {
	// Object 7 is free without an attachment, 99 is past the table and object 5
	// is live with generation 0.
	for target in ([]string{"7 0 R", "99 0 R", "0 0 R", "5 1 R"}) {
		lang := basic_default()
		lang.catalog_extra = fmt.tprintf("/Lang %s", target)
		expect_refusal(t, lang, .Damaged, .Missing_Reference)
		nested := basic_default()
		nested.info_body = fmt.tprintf("[ 1 [ [ %s ] ] ]", target)
		expect_refusal(t, nested, .Damaged, .Missing_Reference)
		page := basic_default()
		page.info_body = fmt.tprintf("<< /Type /Page /Parent 2 0 R /Contents %s >>", target)
		expect_refusal(t, page, .Damaged, .Missing_Reference)
	}

	// The same on the page that /Kids reaches, not only on an unused one.
	for target in ([]string{"7 0 R", "99 0 R", "5 1 R"}) {
		reached := basic_default()
		reached.page_contents = target
		built := build_basic(reached)
		defer delete(built.buf)
		text := string(built.buf[:])
		testing.expect(t, strings.contains(text, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"))
		testing.expect(t, strings.contains(text, fmt.tprintf("3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents %s >>\nendobj", target)))
		expect_refusal(t, reached, .Damaged, .Missing_Reference)
	}

	// Valid forward references, and text that only looks like a reference.
	ok := basic_default()
	ok.catalog_extra = "/Lang 5 0 R"
	ok.info_body = "[ (99 0 R) <393920302052> [ 2 0 R ] ]"
	ok.content_data = "99 0 R"
	ok.page_contents = "5 0 R"
	fx := build_basic(ok)
	defer delete(fx.buf)
	b: Budget
	ins, f := inspect(fx.buf[:], &b, context.allocator)
	testing.expect_value(t, f.status, Status.Ok)
	release(&ins)

	// The visit is charged before the target is judged.
	bad := basic_default()
	bad.catalog_extra = "/Lang 7 0 R"
	broken := build_basic(bad)
	defer delete(broken.buf)
	measured: Budget
	_, mf := inspect(broken.buf[:], &measured, context.allocator)
	testing.expect_value(t, mf.finding, Finding.Missing_Reference)
	fits := Budget{tokens = MAX_TOKENS - measured.tokens}
	_, ff := inspect(broken.buf[:], &fits, context.allocator)
	testing.expect_value(t, ff.finding, Finding.Missing_Reference)
	short := Budget{tokens = MAX_TOKENS - measured.tokens + 1}
	_, sf := inspect(broken.buf[:], &short, context.allocator)
	testing.expect_value(t, sf.status, Status.Limit)
	testing.expect_value(t, sf.limit, Limit.Tokens)
}

// --- the decode copy ------------------------------------------------------------------------

@(private = "file")
Bits :: struct {
	out:        ^[dynamic]u8,
	acc, count: u32,
}

@(private = "file")
put_bits :: proc(w: ^Bits, value, n: u32) {
	w.acc |= value << w.count
	w.count += n
	for w.count >= 8 {
		append(w.out, u8(w.acc))
		w.acc >>= 8
		w.count -= 8
	}
}

// A Huffman code is sent from its high bit.
@(private = "file")
put_code :: proc(w: ^Bits, code, n: u32) {
	for k := int(n) - 1; k >= 0; k -= 1 {
		put_bits(w, (code >> u32(k)) & 1, 1)
	}
}

// 8 MiB of zeros in one fixed block: a literal, 32513 matches of 258 bytes at
// distance 1 and 253 literals: 1 + 32513 * 258 + 253 = 8388608.
@(private = "file")
zeros_8mib :: proc(out: ^[dynamic]u8) {
	append(out, 0x78, 0x9c)
	w := Bits{out = out}
	put_bits(&w, 1, 1) // last block
	put_bits(&w, 1, 2) // fixed codes
	put_code(&w, 0x30, 8) // literal 0
	for _ in 0 ..< 32513 {
		put_code(&w, 0xC5, 8) // length code 285
		put_code(&w, 0, 5) // distance 1
	}
	for _ in 0 ..< 253 {
		put_code(&w, 0x30, 8)
	}
	put_code(&w, 0, 7) // end of block
	if w.count > 0 {
		put_bits(&w, 0, 8 - w.count)
	}
	// Adler-32 of n zeros is (n mod 65521) << 16 | 1: here 1920.
	append(out, 0x07, 0x80, 0x00, 0x01)
}

@(test)
test_validation_keeps_no_copy_of_a_decoded_stream :: proc(t: ^testing.T) {
	N :: 8 << 20
	z := make([dynamic]u8, context.allocator)
	defer delete(z)
	zeros_8mib(&z)
	for keep in ([2]bool{false, true}) {
		ta: Test_Alloc
		test_alloc_init(&ta)
		defer test_alloc_destroy(&ta)
		a := test_allocator(&ta)
		b: Budget
		out, n, f := stream_bytes(z[:], 0, u64(len(z)), true, &b, keep, a)
		testing.expect_value(t, f.status, Status.Ok)
		testing.expect_value(t, n, u64(N))
		testing.expect_value(t, b.charge, u64(len(z) + N))
		// One buffer grows to the size; extraction adds one exact copy.
		testing.expect_value(t, ta.allocs, 2 if keep else 1)
		testing.expect_value(t, ta.peak, 2 * N if keep else N)
		testing.expect_value(t, ta.used, N if keep else 0)
		testing.expect_value(t, len(out), N if keep else 0)
		delete(out, a)
		testing.expect_value(t, len(ta.live), 0)
		testing.expect_value(t, ta.bad, 0)
	}
}

// --- publication decision -----------------------------------------------------------------

@(test)
test_pub_step_success_path :: proc(t: ^testing.T) {
	s := pub_init()
	testing.expect_value(t, s.remaining, u64(MAX_PUBLISHED))
	s = pub_step(s, {op = .Admit, used = 0, files = 2, bytes = 100})
	testing.expect_value(t, s.phase, Pub_Phase.Admitted)
	testing.expect_value(t, s.remaining, u64(MAX_PUBLISHED - 100))
	s = pub_step(s, {op = .Grant, ok = true})
	s = pub_step(s, {op = .Stage, files = 2})
	s = pub_step(s, {op = .Verify, files = 2, ok = true})
	testing.expect(t, s.may_rename)
	testing.expect(t, !s.committed)
	s = pub_step(s, {op = .Rename, ok = true})
	testing.expect(t, s.committed && !s.may_rename)
	s = pub_step(s, {op = .Report, ok = false})
	testing.expect_value(t, s.err, Pub_Err.Report_Failed)
	testing.expect(t, s.committed, "a reporting failure keeps the commit")
}

@(test)
test_pub_step_refusals :: proc(t: ^testing.T) {
	s := pub_step(pub_init(), {op = .Admit, used = 5, files = 1, bytes = max(u64)})
	testing.expect_value(t, s.err, Pub_Err.Budget) // wraps if added
	s = pub_step(pub_init(), {op = .Admit, used = 0, files = 1, bytes = MAX_PUBLISHED})
	testing.expect_value(t, s.err, Pub_Err.None) // equality
	testing.expect_value(t, s.remaining, u64(0))
	s = pub_step(pub_init(), {op = .Admit, used = 0, files = 1, bytes = MAX_PUBLISHED + 1})
	testing.expect_value(t, s.err, Pub_Err.Budget)
	s = pub_step(pub_init(), {op = .Admit, files = 0})
	testing.expect_value(t, s.err, Pub_Err.Empty)
	s = pub_step(pub_init(), {op = .Admit, files = MAX_FILES + 1})
	testing.expect_value(t, s.err, Pub_Err.Budget)
	good := pub_step(pub_init(), {op = .Admit, files = 1, bytes = 1})
	s = pub_step(good, {op = .Grant, ok = false})
	testing.expect_value(t, s.err, Pub_Err.Grant_Denied)
	granted := pub_step(good, {op = .Grant, ok = true})
	s = pub_step(granted, {op = .Stage, files = 0})
	testing.expect_value(t, s.err, Pub_Err.Missing_File)
	staged := pub_step(granted, {op = .Stage, files = 1})
	s = pub_step(staged, {op = .Verify, files = 1, ok = false})
	testing.expect_value(t, s.err, Pub_Err.Byte_Mismatch)
	testing.expect(t, !s.may_rename)
	verified := pub_step(staged, {op = .Verify, files = 1, ok = true})
	s = pub_step(verified, {op = .Rename, ok = false})
	testing.expect_value(t, s.err, Pub_Err.Collision)
	testing.expect(t, !s.committed)
	s = pub_step(granted, {op = .Rename, ok = true})
	testing.expect_value(t, s.err, Pub_Err.Order)
	testing.expect(t, !s.committed)
}

// --- pure helpers ---------------------------------------------------------------------------

@(test)
test_leaf_names_and_grant_paths :: proc(t: ^testing.T) {
	buf: [LEAF_BYTES]u8
	testing.expect_value(t, leaf_name(buf[:], false, 0), "attachment-0000.bin")
	testing.expect_value(t, leaf_name(buf[:], false, 255), "attachment-0255.bin")
	testing.expect_value(t, leaf_name(buf[:], true, 17), "image-0017.bin")
	testing.expect(t, grant_path_ok("/a/b"))
	testing.expect(t, !grant_path_ok("a/b"))
	testing.expect(t, !grant_path_ok("/"))
	testing.expect(t, !grant_path_ok("/a//b"))
	testing.expect(t, !grant_path_ok("/a/b/"))
	testing.expect(t, !grant_path_ok("/a/./b"))
	testing.expect(t, !grant_path_ok("/a/../b"))
	testing.expect(t, !grant_path_ok("/a/b\x00c"))
	testing.expect(t, !grant_path_ok(""))
}

@(test)
test_inspect_trailer_info_is_judged_after_parsing :: proc(t: ^testing.T) {
	inventory :: proc(t: ^testing.T, o: Basic) -> (pages, embedded, images: int) {
		fx := build_basic(o)
		defer delete(fx.buf)
		b: Budget
		ins, f := inspect(fx.buf[:], &b, context.allocator)
		testing.expectf(t, f.status == .Ok, "%v %v", f.status, f.finding)
		if f.status != .Ok {
			return -1, -1, -1
		}
		defer release(&ins)
		return ins.pages, len(ins.attachments), len(ins.images)
	}
	plain := basic_default()
	plain.with_image = true
	// Missing Info stays valid.
	pages, embedded, images := inventory(t, plain)
	titled := plain
	titled.info_body = "<< /Title (Synthetic) >>"
	titled.trailer_extra = "/Info 6 0 R"
	titled_pages, titled_embedded, titled_images := inventory(t, titled)
	testing.expect_value(t, pages, 1)
	testing.expect_value(t, images, 1)
	testing.expect_value(t, titled_pages, pages)
	testing.expect_value(t, titled_embedded, embedded)
	testing.expect_value(t, titled_images, images)

	scalar := titled
	scalar.info_body = "42"
	expect_refusal(t, scalar, .Damaged, .Trailer)
	stream := titled
	stream.info_body = "/Title (Synthetic)"
	stream.info_stream = true
	expect_refusal(t, stream, .Damaged, .Trailer)
	free := titled
	free.trailer_extra = "/Info 7 0 R"
	expect_refusal(t, free, .Damaged, .Missing_Reference)
	generation := titled
	generation.trailer_extra = "/Info 6 1 R"
	expect_refusal(t, generation, .Damaged, .Missing_Reference)
	direct := titled
	direct.trailer_extra = "/Info << /Title (Synthetic) >>"
	expect_refusal(t, direct, .Damaged, .Missing_Reference)
}

// A zlib stream of `empty` empty fixed blocks, ten bits each, then a final one.
@(private = "file")
fixed_blocks :: proc(empty: int) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, 0x78, 0x9c)
	bits, used: u32
	for i in 0 ..= empty {
		// The last-block bit, block type 01 and the seven zero bits of end of block.
		block: u32 = 0b011 if i == empty else 0b010
		bits |= block << used
		used += 10
		for used >= 8 {
			append(&out, u8(bits))
			bits >>= 8
			used -= 8
		}
	}
	if used > 0 {
		append(&out, u8(bits))
	}
	// Adler-32 of nothing.
	append(&out, 0, 0, 0, 1)
	return out[:]
}

@(test)
test_inflate_fixed_tables_are_built_once :: proc(t: ^testing.T) {
	// Stored "abc": no fixed block.
	stored := [14]u8{0x78, 0x01, 0x01, 0x03, 0x00, 0xfc, 0xff, 'a', 'b', 'c', 0x02, 0x4d, 0x01, 0x27}
	builds := 0
	out, st := inflate_counted(stored[:], 3, context.allocator, &builds)
	testing.expect_value(t, st, Inflate_Status.Ok)
	testing.expect_value(t, builds, 0)
	delete(out)
	for empty in ([2]int{0, 10_000}) {
		builds = 0
		out, st = inflate_counted(fixed_blocks(empty), 0, context.allocator, &builds)
		testing.expect_value(t, st, Inflate_Status.Ok)
		testing.expect_value(t, len(out), 0)
		testing.expect_value(t, builds, 1)
		delete(out)
	}
	// Stored "ab" (not final), then a final fixed block holding "c": the code of
	// 'c' is 0x30 + 99 in eight bits, sent from its high bit, then end of block.
	mixed := [16]u8{0x78, 0x01, 0x00, 0x02, 0x00, 0xfd, 0xff, 'a', 'b', 0x4b, 0x06, 0x00, 0x02, 0x4d, 0x01, 0x27}
	builds = 0
	out, st = inflate_counted(mixed[:], 3, context.allocator, &builds)
	testing.expect_value(t, st, Inflate_Status.Ok)
	testing.expect_value(t, string(out), "abc")
	testing.expect_value(t, builds, 1)
	delete(out)

	Case :: struct {
		input:  []u8,
		cap:    u64,
		status: Inflate_Status,
	}
	wrong := mixed
	wrong[15] = 0x28
	trailing: [17]u8
	copy(trailing[:], mixed[:])
	for c in ([]Case{
		{wrong[:], 3, .Bad_Data},
		{mixed[:11], 3, .Bad_Data},
		{trailing[:], 3, .Bad_Data},
		{mixed[:], 2, .Over_Cap},
	}) {
		out, st = inflate_counted(c.input, c.cap, context.allocator, nil)
		testing.expect_value(t, st, c.status)
		testing.expect(t, out == nil)
	}
}
