#+test
package pdfinspect

import "core:mem"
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
Fail_Alloc :: struct {
	inner:   mem.Allocator,
	counter: int,
	fail_at: int,
}

@(private = "file")
fail_alloc_proc :: proc(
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
	fa := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		fa.counter += 1
		if fa.counter == fa.fail_at {
			return nil, .Out_Of_Memory
		}
	}
	return fa.inner.procedure(fa.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_inspect_allocation_failures_leak_nothing :: proc(t: ^testing.T) {
	o := basic_default()
	o.with_image = true
	o.with_att = true
	o.att_flate = true
	fx := build_basic(o)
	defer delete(fx.buf)
	completed := false
	for n in 1 ..< 600 {
		fa := Fail_Alloc{inner = context.allocator, fail_at = n}
		alloc := mem.Allocator{procedure = fail_alloc_proc, data = &fa}
		b: Budget
		ins, f := inspect(fx.buf[:], &b, alloc)
		if f.status == .Ok {
			release(&ins)
			completed = true
			break
		}
		testing.expect_value(t, f.status, Status.No_Memory)
		testing.expect(t, ins.attachments == nil && ins.images == nil)
	}
	testing.expect(t, completed, "inspection must succeed once no allocation fails")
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
