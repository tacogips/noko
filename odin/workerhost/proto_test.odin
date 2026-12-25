#+test
package workerhost

import "core:testing"
import anydoc "../anydoc"
import placement "../placement"

@(private = "file")
parse :: proc(text: string) -> (Reject, Items) {
	items: Items
	r := parse_items(transmute([]u8)text, &items)
	return r, items
}

@(test)
parse_accepts_one_closed_array_in_input_order :: proc(t: ^testing.T) {
	r, items := parse(`[ {"name":"a.csv","head":"eCx5"} , {"head":"JVBERi0=","name":"b.PDF"} ]`)
	testing.expect_value(t, r, Reject.None)
	testing.expect_value(t, items.n, 2)
	testing.expect_value(t, string(items.item[0].name[:items.item[0].name_len]), "a.csv")
	testing.expect_value(t, string(items.item[0].head[:items.item[0].head_len]), "x,y")
	testing.expect_value(t, string(items.item[1].name[:items.item[1].name_len]), "b.PDF")
	testing.expect_value(t, string(items.item[1].head[:items.item[1].head_len]), "%PDF-")
}

@(test)
parse_accepts_plain_mixed_case_names :: proc(t: ^testing.T) {
	r, items := parse(`[{"name":"aA.csv","head":""}]`)
	testing.expect_value(t, r, Reject.None)
	testing.expect_value(t, items.n, 1)
	testing.expect_value(t, string(items.item[0].name[:items.item[0].name_len]), "aA.csv")
}

@(test)
parse_rejects_everything_outside_the_closed_grammar :: proc(t: ^testing.T) {
	cases := [?]struct {
		text: string,
		want: Reject,
	} {
		{``, .Json},
		{`{}`, .Json},
		{`[]`, .Count},
		{`[{"name":"a.csv","head":""}] x`, .Json},
		{`[{"name":"a.csv","head":""}]]`, .Json},
		{`[{"name":"a.csv"}]`, .Fields},
		{`[{"head":""}]`, .Fields},
		{`[{"name":"a.csv","name":"b.csv","head":""}]`, .Fields},
		{`[{"name":"a.csv","head":"","head":""}]`, .Fields},
		{`[{"name":"a.csv","head":"","extra":""}]`, .Fields},
		{`[{"name":"a/b.csv","head":""}]`, .Name},
		{`[{"name":"..","head":""}]`, .Name},
		{`[{"name":".","head":""}]`, .Name},
		{`[{"name":"","head":""}]`, .Name},
		{`[{"name":"a\x41.csv","head":""}]`, .Json}, // strings carry no escapes
		{`[{"name":"a\\.csv","head":""}]`, .Json},
		{`[{"name":"a b.csv","head":""}]`, .Name},
		{`[{"name":"a.csv","head":"eCx"}]`, .Head},
		{`[{"name":"a.csv","head":"eCx5\n"}]`, .Json},
		{`[{"name":"a.csv","head":"eC=5"}]`, .Head},
		{`[{"name":"a.csv","head":"eCy="}]`, .Head}, // non-canonical padding bits
		{`[{"name":"a.csv","head":1}]`, .Json},
	}
	for c in cases {
		r, _ := parse(c.text)
		testing.expectf(t, r == c.want, "%q gave %v, want %v", c.text, r, c.want)
	}
}

@(test)
parse_bounds_items_names_and_heads :: proc(t: ^testing.T) {
	item := `{"name":"a.csv","head":""}`
	// 16 items are fine and 17 are not.
	text: [1024]u8
	n := 0
	text[n] = '['
	n += 1
	for i in 0 ..< 17 {
		if i > 0 {
			text[n] = ','
			n += 1
		}
		copy(text[n:], item)
		n += len(item)
	}
	text[n] = ']'
	n += 1
	items: Items
	testing.expect_value(t, parse_items(text[:n], &items), Reject.Count)
	// A name of 65 characters is refused and 64 is accepted.
	long: [200]u8
	for i in 0 ..< len(long) {long[i] = 'a'}
	check :: proc(name_len: int, want: Reject, t: ^testing.T, buf: []u8) {
		doc: [400]u8
		pre := `[{"name":"`
		post := `","head":""}]`
		m := 0
		copy(doc[m:], pre)
		m += len(pre)
		copy(doc[m:], buf[:name_len])
		m += name_len
		copy(doc[m:], post)
		m += len(post)
		it: Items
		testing.expect_value(t, parse_items(doc[:m], &it), want)
	}
	check(64, .None, t, long[:])
	check(65, .Name, t, long[:])
	// A head of 4096 bytes decodes and 4097 does not.
	big: [8192]u8
	for i in 0 ..< len(big) {big[i] = 'A'}
	head :: proc(chars: int, want: Reject, t: ^testing.T, filler: []u8) {
		doc: [8300]u8
		pre := `[{"name":"a","head":"`
		post := `"}]`
		m := 0
		copy(doc[m:], pre)
		m += len(pre)
		copy(doc[m:], filler[:chars])
		m += chars
		copy(doc[m:], post)
		m += len(post)
		it: Items
		testing.expect_value(t, parse_items(doc[:m], &it), want)
	}
	head(5464, .Head, t, big[:]) // 4098 bytes
	head(5460, .None, t, big[:]) // 4095 bytes
	// Oversized input is refused before parsing.
	huge := make([]u8, MAX_STDIN + 1)
	defer delete(huge)
	testing.expect_value(t, parse_items(huge, &items), Reject.Size)
}

@(test)
base64_is_canonical_only :: proc(t: ^testing.T) {
	out: [8]u8
	n, ok := decode_base64(transmute([]u8)string("TWFu"), out[:])
	testing.expect(t, ok && string(out[:n]) == "Man")
	n, ok = decode_base64(transmute([]u8)string("TWE="), out[:])
	testing.expect(t, ok && string(out[:n]) == "Ma")
	n, ok = decode_base64(transmute([]u8)string("TQ=="), out[:])
	testing.expect(t, ok && string(out[:n]) == "M")
	n, ok = decode_base64(nil, out[:])
	testing.expect(t, ok && n == 0)
	for bad in ([]string{"TQ", "TR==", "TWF=", "T===", "=WFu", "TW=u", "TWFu====", "T WFu", "TQ=A"}) {
		_, good := decode_base64(transmute([]u8)bad, out[:])
		testing.expectf(t, !good, "%q must be refused", bad)
	}
}

@(test)
classification_matches_the_pure_detector :: proc(t: ^testing.T) {
	buf: [128]u8
	text, code := classify(transmute([]u8)string("note.TXT"), transmute([]u8)string("%PDF-1.7"), buf[:])
	testing.expect_value(t, string(text), "format=Pdf failure=None")
	f, fl := code_names(code)
	testing.expect_value(t, f, anydoc.Format.Pdf)
	testing.expect_value(t, fl, anydoc.Failure.None)
	text, _ = classify(transmute([]u8)string("data.CsV"), nil, buf[:])
	testing.expect_value(t, string(text), "format=Csv failure=None")
	text, _ = classify(transmute([]u8)string("a.csv"), transmute([]u8)string("PK\x03\x04"), buf[:])
	testing.expect_value(t, string(text), "format=Unknown failure=Unsupported")
	text, _ = classify(transmute([]u8)string("x"), nil, buf[:])
	testing.expect_value(t, string(text), "format=Unknown failure=Unsupported")
}

@(test)
dispatch_binds_every_field_and_round_trips :: proc(t: ^testing.T) {
	d := Dispatch {
		batch_len = 4,
		b = placement.Binding{idx = 3, slot = 1, epoch = 9, attempt = 2, gen = 77, deadline = 123456},
		name_len = 5,
		length = 11,
		inc = {1, 2, 3, 4, 5, 6, 7, 8},
	}
	copy(d.batch[:], "abcd")
	copy(d.name[:], "a.csv")
	d.sha[0], d.image[31] = 0xAA, 0x55
	buf: [MAX_FRAME]u8
	bytes := encode_dispatch(&d, buf[:])
	back, ok := decode_dispatch(bytes)
	testing.expect(t, ok)
	testing.expect(t, back == d)
	// A different binding field changes the canonical bytes.
	for variant in 0 ..< 6 {
		e := d
		switch variant {
		case 0: e.b.gen += 1
		case 1: e.b.attempt = 1
		case 2: e.b.epoch += 1
		case 3: e.b.slot = 0
		case 4: e.b.deadline += 1
		case 5: e.sha[1] = 1
		}
		other: [MAX_FRAME]u8
		testing.expect(t, string(encode_dispatch(&e, other[:])) != string(bytes))
	}
}

@(test)
dispatch_rejects_foreign_policy_limits_and_shapes :: proc(t: ^testing.T) {
	d := Dispatch {
		batch_len = 1,
		b = placement.Binding{idx = 0, slot = 0, epoch = 1, attempt = 1, gen = 1, deadline = 5},
		name_len = 1,
		length = 0,
	}
	d.batch[0], d.name[0] = 'b', 'n'
	buf: [MAX_FRAME]u8
	good := string(encode_dispatch(&d, buf[:]))
	replaced :: proc(text, from, to: string, out: []u8) -> []u8 {
		// Replaces the first occurrence, keeping the result in out.
		for i in 0 ..= len(text) - len(from) {
			if text[i:i + len(from)] == from {
				m := copy(out, text[:i])
				m += copy(out[m:], to)
				m += copy(out[m:], text[i + len(from):])
				return out[:m]
			}
		}
		return out[:copy(out, text)]
	}
	cases := [?][2]string {
		{"policy=native", "policy=container"},
		{"cpu=10", "cpu=11"},
		{"nofile=32", "nofile=64"},
		{"fsize=65536", "fsize=1"},
		{"core=0", "core=1"},
		{"attempt=1", "attempt=3"},
		{"attempt=1", "attempt=0"},
		{"gen=1 ", "gen=0 "},
		{"slot=0", "slot=2"},
		{"op=classify", "op=convert"},
		{"D1 ", "D2 "},
		{"len=0", "len=4097"},
		{"idx=0", "idx=16"},
	}
	for c in cases {
		scratch: [MAX_FRAME]u8
		_, ok := decode_dispatch(replaced(good, c[0], c[1], scratch[:]))
		testing.expectf(t, !ok, "%q -> %q must be refused", c[0], c[1])
	}
	_, ok := decode_dispatch(transmute([]u8)string(good))
	testing.expect(t, ok)
	_, ok = decode_dispatch(transmute([]u8)string(good[:len(good) - 1]))
	testing.expect(t, !ok)
	trailing := [MAX_FRAME]u8{}
	n := copy(trailing[:], good)
	n += copy(trailing[n:], " x=1")
	_, ok = decode_dispatch(trailing[:n])
	testing.expect(t, !ok)
}

@(test)
frames_are_length_bounded_and_survive_split_delivery :: proc(t: ^testing.T) {
	wire: [64]u8
	n1 := encode_frame(transmute([]u8)string("HELLO"), wire[:])
	n2 := encode_frame(transmute([]u8)string("GO"), wire[n1:])
	testing.expect_value(t, n1, 9)
	testing.expect_value(t, n2, 6)
	r := Reader{}
	out: [32]u8
	// Delivery in three pieces.
	copy(r.buf[:], wire[:3])
	r.n = 3
	_, st := reader_take(&r, out[:])
	testing.expect_value(t, st, Read_Status.More)
	copy(r.buf[3:], wire[3:12])
	r.n = 12
	n, st2 := reader_take(&r, out[:])
	testing.expect_value(t, st2, Read_Status.Frame)
	testing.expect_value(t, string(out[:n]), "HELLO")
	testing.expect_value(t, r.n, 3)
	copy(r.buf[3:], wire[12:15])
	r.n = 6
	n, st2 = reader_take(&r, out[:])
	testing.expect_value(t, st2, Read_Status.Frame)
	testing.expect_value(t, string(out[:n]), "GO")
	// Empty, oversized and impossible frames are malformed.
	big := Reader{}
	big.buf[2], big.buf[3] = 0x20, 0x01 // 8193
	big.n = 4
	_, st = reader_take(&big, out[:])
	testing.expect_value(t, st, Read_Status.Bad)
	zero := Reader{}
	zero.n = 4
	_, st = reader_take(&zero, out[:])
	testing.expect_value(t, st, Read_Status.Bad)
	testing.expect_value(t, encode_frame(nil, wire[:]), 0)
	toobig: [MAX_FRAME + 1]u8
	room: [MAX_FRAME + 8]u8
	testing.expect_value(t, encode_frame(toobig[:], room[:]), 0)
}
