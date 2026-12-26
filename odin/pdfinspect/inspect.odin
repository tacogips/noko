package pdfinspect

// Public inspection over borrowed snapshot bytes.
//
// `inspect` checks the whole structure of the file before it reports any
// row. It never opens a path and never interprets stream payloads.
// Strings in the result are copies owned by the caller allocator. The
// caller releases an Inspection once with `release`.

import "core:mem"
import "core:slice"

Source :: enum u8 {
	Tree,
	Annotation,
}

Color :: enum u8 {
	Gray,
	RGB,
}

// `enc_off` and `enc_len` locate the encoded stream in the snapshot. They
// are the only way back to the payload and are checked on every use.
Attachment :: struct {
	index:       int,
	source:      Source,
	name:        string,
	subtype:     string,
	has_subtype: bool,
	flate:       bool,
	enc_off:     u64,
	enc_len:     u64,
	decoded:     u64,
	obj, gen:    u32,
}

Image :: struct {
	index:         int,
	page:          u32,
	obj, gen:      u32,
	width, height: u32,
	color:         Color,
	flate:         bool,
	enc_off:       u64,
	enc_len:       u64,
	decoded:       u64,
}

Inspection :: struct {
	pages:       int,
	attachments: []Attachment,
	images:      []Image,
	allocator:   mem.Allocator,
}

release :: proc(ins: ^Inspection) {
	for att in ins.attachments {
		delete(att.name, ins.allocator)
		if att.has_subtype {
			delete(att.subtype, ins.allocator)
		}
	}
	if ins.attachments != nil {
		delete(ins.attachments, ins.allocator)
	}
	if ins.images != nil {
		delete(ins.images, ins.allocator)
	}
	ins^ = {}
}

@(private)
Off_Key :: struct {
	off: u32,
	num: u32,
}

@(private)
all_ws :: proc(b: []u8) -> bool {
	for c in b {
		if !is_ws(c) {
			return false
		}
	}
	return true
}

// Admits the header, startxref, EOF and one classic xref table.
@(private)
read_structure :: proc(p: ^Parser, a: mem.Allocator) -> (header_end, xref_off, trailer_at: int, f: Failure) {
	b := p.b
	n := len(b)
	if n < 9 || string(b[:7]) != "%PDF-1." || b[7] < '0' || b[7] > '7' || b[8] != '\n' {
		return 0, 0, 0, damaged(.Header)
	}
	header_end = 9
	if header_end < n && b[header_end] == '%' {
		if header_end + 6 > n || b[header_end + 5] != '\n' {
			return 0, 0, 0, damaged(.Header)
		}
		for k in 1 ..= 4 {
			if b[header_end + k] < 0x80 {
				return 0, 0, 0, damaged(.Header)
			}
		}
		header_end += 6
	}
	if n < 40 || string(b[n - 7:]) != "\n%%EOF\n" {
		return 0, 0, 0, damaged(.Tail)
	}
	j := n - 7
	k := j
	for k > 0 && is_digit(b[k - 1]) && j - k < 10 {
		k -= 1
	}
	if k == j || k < 10 || b[k - 1] != '\n' || string(b[k - 10:k - 1]) != "startxref" {
		return 0, 0, 0, damaged(.Startxref)
	}
	sx := k - 10
	off: u64
	for c in b[k:j] {
		off = off * 10 + u64(c - '0')
	}
	if off < u64(header_end) || off >= u64(sx) || off + 5 > u64(n) || string(b[off:off + 5]) != "xref\n" {
		return 0, 0, 0, damaged(.Startxref)
	}
	xref_off = int(off)

	// One subsection "0 N".
	p.pos = xref_off + 5
	if p.pos >= n || b[p.pos] != '0' || p.pos + 1 >= n || b[p.pos + 1] != ' ' {
		return 0, 0, 0, damaged(.Xref)
	}
	p.pos += 2
	count, ok := read_uint(p, 6)
	if !ok || p.pos >= n || b[p.pos] != '\n' {
		return 0, 0, 0, damaged(.Xref)
	}
	p.pos += 1
	if count > MAX_SLOTS {
		return 0, 0, 0, limited(.Slots)
	}
	if count < 2 {
		return 0, 0, 0, damaged(.Xref)
	}
	slots := int(count)
	if p.pos + 20 * slots > sx {
		return 0, 0, 0, damaged(.Xref)
	}
	objs, err := make([]Obj, slots, a)
	if err != nil {
		return 0, 0, 0, Failure{status = .No_Memory}
	}
	p.objs = objs
	for s in 0 ..< slots {
		e := b[p.pos + 20 * s:p.pos + 20 * s + 20]
		for c in 0 ..< 10 {
			if !is_digit(e[c]) {
				return 0, 0, 0, damaged(.Xref_Entry)
			}
		}
		for c in 11 ..< 16 {
			if !is_digit(e[c]) {
				return 0, 0, 0, damaged(.Xref_Entry)
			}
		}
		if e[10] != ' ' || e[16] != ' ' {
			return 0, 0, 0, damaged(.Xref_Entry)
		}
		eol := string(e[18:20])
		if eol != " \n" && eol != " \r" && eol != "\r\n" {
			return 0, 0, 0, damaged(.Xref_Entry)
		}
		offset: u64
		for c in 0 ..< 10 {
			offset = offset * 10 + u64(e[c] - '0')
		}
		gen: u64
		for c in 11 ..< 16 {
			gen = gen * 10 + u64(e[c] - '0')
		}
		if gen > 65535 {
			return 0, 0, 0, damaged(.Xref_Entry)
		}
		switch e[17] {
		case 'n':
			if s == 0 || offset < u64(header_end) || offset >= u64(xref_off) {
				return 0, 0, 0, damaged(.Xref_Entry)
			}
			objs[s] = Obj{live = true, gen = u16(gen), off = u32(offset)}
		case 'f':
			if s == 0 && (gen != 65535 || offset != 0) {
				return 0, 0, 0, damaged(.Xref_Entry)
			}
			if s != 0 && offset != 0 {
				return 0, 0, 0, damaged(.Xref_Entry)
			}
		case:
			return 0, 0, 0, damaged(.Xref_Entry)
		}
	}
	p.pos += 20 * slots
	skip_ws(p)
	if !starts(p, "trailer") || !at_end_token(p, p.pos + 7) {
		return 0, 0, 0, damaged(.Trailer)
	}
	p.pos += 7
	trailer_at = p.pos
	return header_end, xref_off, trailer_at, {}
}

@(private)
// `info` is the object number of the document information dictionary, 0 without
// one. Objects are not parsed yet, so check_info judges its value later.
read_trailer :: proc(p: ^Parser, sx_end: int, slots: int) -> (root, info: u32, f: Failure) {
	d, ok := parse_value(p, 0)
	if !ok {
		return 0, 0, p.fail
	}
	if p.nodes[d].kind != .Dict {
		return 0, 0, damaged(.Trailer)
	}
	skip_ws(p)
	if p.pos != sx_end {
		return 0, 0, damaged(.Trailer)
	}
	if _, enc := dict_find(p, d, "Encrypt"); enc {
		return 0, 0, Failure{status = .Encrypted}
	}
	if _, prev := dict_find(p, d, "Prev"); prev {
		return 0, 0, damaged(.Revision)
	}
	if _, stm := dict_find(p, d, "XRefStm"); stm {
		return 0, 0, damaged(.Revision)
	}
	if !dict_only(p, d, {"Size", "Root", "Info", "ID"}) {
		return 0, 0, damaged(.Trailer)
	}
	sv, has := dict_find(p, d, "Size")
	size: i64
	sok: bool
	if has {
		size, sok = node_int(p, sv)
	}
	if !has || !sok || size != i64(slots) {
		return 0, 0, damaged(.Trailer)
	}
	rv, rhas := dict_find(p, d, "Root")
	if !rhas || p.nodes[rv].kind != .Ref {
		return 0, 0, damaged(.Trailer)
	}
	if iv, ihas := dict_find(p, d, "Info"); ihas {
		num, rok := resolve(p, iv)
		if !rok {
			return 0, 0, p.fail
		}
		info = num
	}
	if idv, idhas := dict_find(p, d, "ID"); idhas {
		if p.nodes[idv].kind != .Array {
			return 0, 0, damaged(.Trailer)
		}
		ids := array_items(p, idv)
		if len(ids) != 2 || p.nodes[ids[0]].kind != .Str || p.nodes[ids[1]].kind != .Str {
			return 0, 0, damaged(.Trailer)
		}
	}
	return rv, info, {}
}

// The information dictionary must be a plain dictionary, judged after the
// objects were parsed.
@(private)
check_info :: proc(p: ^Parser, info: u32) -> Failure {
	if info == 0 {
		return {}
	}
	o := p.objs[info]
	if o.stream || p.nodes[o.root].kind != .Dict {
		return damaged(.Trailer)
	}
	return {}
}

@(private)
read_objects :: proc(p: ^Parser, header_end, xref_off: int, a: mem.Allocator) -> Failure {
	live := 0
	for o in p.objs {
		if o.live {
			live += 1
		}
	}
	keys, err := make([]Off_Key, live, a)
	if err != nil {
		return Failure{status = .No_Memory}
	}
	defer delete(keys, a)
	k := 0
	for o, num in p.objs {
		if o.live {
			keys[k] = Off_Key{off = o.off, num = u32(num)}
			k += 1
		}
	}
	slice.sort_by(keys, proc(x, y: Off_Key) -> bool {return x.off < y.off})
	prev_end := header_end
	for key in keys {
		off := int(key.off)
		if off < prev_end {
			return damaged(.Object_Overlap)
		}
		if !all_ws(p.b[prev_end:off]) {
			return damaged(.Object_Gap)
		}
		if !parse_indirect(p, off, int(key.num), p.objs[key.num].gen) {
			return p.fail
		}
		prev_end = int(p.objs[key.num].end)
	}
	if prev_end > xref_off {
		return damaged(.Object_Overlap)
	}
	if !all_ws(p.b[prev_end:xref_off]) {
		return damaged(.Object_Gap)
	}
	return {}
}

// Returns the stream filter. Only none and one FlateDecode without
// parameters are understood.
@(private)
stream_filter :: proc(p: ^Parser, d: u32) -> (flate: bool, f: Failure) {
	for key in ([?]string{"DecodeParms", "DP", "F", "FFilter", "FDecodeParms"}) {
		if _, found := dict_find(p, d, key); found {
			return false, unsupported(.Unsupported_Filter)
		}
	}
	fv, has := dict_find(p, d, "Filter")
	if !has {
		return false, {}
	}
	node := fv
	if p.nodes[node].kind == .Array {
		items := array_items(p, node)
		if len(items) != 1 {
			return false, unsupported(.Unsupported_Filter)
		}
		node = items[0]
	}
	if !node_is_name(p, node, "FlateDecode") {
		return false, unsupported(.Unsupported_Filter)
	}
	return true, {}
}

// Checks one stream and charges it. With `keep` the decoded bytes are
// returned and owned by the caller. The decoder output is bounded by the
// smaller of the stream cap and the remaining charge before it runs.
@(private)
stream_bytes :: proc(
	bytes: []u8,
	off, length: u64,
	flate: bool,
	b: ^Budget,
	keep: bool,
	a: mem.Allocator,
) -> (out: []u8, decoded: u64, f: Failure) {
	if off > u64(len(bytes)) || length > u64(len(bytes)) - off {
		return nil, 0, damaged(.Stream_Length)
	}
	src := bytes[off:off + length]
	if !flate {
		if f = charge_stream(b, length, length); f.status != .Ok {
			return nil, 0, f
		}
		if keep {
			c, err := slice.clone(src, a)
			if err != nil {
				return nil, 0, Failure{status = .No_Memory}
			}
			return c, length, {}
		}
		return nil, length, {}
	}
	if length > MAX_STREAM {
		return nil, 0, limited(.Stream)
	}
	if !spend(&b.charge, length, MAX_CHARGE) {
		return nil, 0, limited(.Charge)
	}
	allow, by_total := decode_allowance(b)
	res: []u8 // stays nil when only the size is wanted
	n: int
	st: Inflate_Status
	if keep {
		res, st = inflate_zlib(src, allow, a)
		n = len(res)
	} else {
		n, st = inflate_size(src, allow, a)
	}
	switch st {
	case .Ok:
	case .Bad_Data:
		return nil, 0, damaged(.Flate_Data)
	case .Over_Cap:
		return nil, 0, limited(.Charge if by_total else .Stream)
	case .No_Memory:
		return nil, 0, Failure{status = .No_Memory}
	}
	if !spend(&b.charge, u64(n), MAX_CHARGE) {
		delete(res, a)
		return nil, 0, limited(.Charge)
	}
	return res, u64(n), {}
}

// Decodes the payload of one inventory row again for publication. Every use
// is charged. The result has exactly `want` bytes and is owned by the caller.
decode_row :: proc(
	bytes: []u8,
	enc_off, enc_len: u64,
	flate: bool,
	want: u64,
	b: ^Budget,
	a: mem.Allocator,
) -> (out: []u8, f: Failure) {
	data, n, fail := stream_bytes(bytes, enc_off, enc_len, flate, b, true, a)
	if fail.status != .Ok {
		return nil, fail
	}
	if n != want {
		delete(data, a)
		return nil, damaged(.Embedded_Size)
	}
	return data, {}
}

// Every reference in the file names a live object, also one that no walk
// visits. The nodes are the parsed syntax only, so text inside a string or a
// stream is not a reference. Each one is charged like a visit, before it is
// checked.
@(private)
check_references :: proc(p: ^Parser) -> Failure {
	for n in p.nodes {
		if n.kind != .Ref {
			continue
		}
		if !tick(p) {
			return p.fail
		}
		if !ref_live(p, n) {
			return damaged(.Missing_Reference)
		}
	}
	return {}
}

@(private)
validate_streams :: proc(p: ^Parser, a: mem.Allocator) -> Failure {
	for num in 1 ..< len(p.objs) {
		o := &p.objs[num]
		if !o.live || !o.stream {
			continue
		}
		flate, f := stream_filter(p, o.root)
		if f.status != .Ok {
			return f
		}
		_, dec, sf := stream_bytes(p.b, u64(o.s_off), u64(o.s_len), flate, p.budget, false, a)
		if sf.status != .Ok {
			return sf
		}
		o.flate = flate
		o.dec = dec
	}
	return {}
}

// Inspects one snapshot. On any failure nothing is owned by the caller.
inspect :: proc(bytes: []u8, budget: ^Budget, a: mem.Allocator) -> (ins: Inspection, f: Failure) {
	if len(bytes) == 0 {
		return {}, damaged(.Header)
	}
	if u64(len(bytes)) > MAX_SNAPSHOT {
		return {}, limited(.Snapshot)
	}
	p := Parser {
		b      = bytes,
		budget = budget,
	}
	p.nodes, _ = make([dynamic]Node, 0, 0, a)
	p.items, _ = make([dynamic]u32, 0, 0, a)
	p.scratch, _ = make([dynamic]u32, 0, 0, a)
	p.pool, _ = make([dynamic]u8, 0, 0, a)
	defer parser_destroy(&p, a)

	header_end, xref_off, trailer_at, sf := read_structure(&p, a)
	if sf.status != .Ok {
		return {}, sf
	}
	sx_end := len(bytes) - 7 // the trailer must end where "startxref" begins
	for sx_end > 0 && is_digit(bytes[sx_end - 1]) {
		sx_end -= 1
	}
	sx_end -= 10 // "startxref\n"
	p.pos = trailer_at
	root, info, tf := read_trailer(&p, sx_end, len(p.objs))
	if tf.status != .Ok {
		return {}, tf
	}
	if of := read_objects(&p, header_end, xref_off, a); of.status != .Ok {
		return {}, of
	}
	if info_fail := check_info(&p, info); info_fail.status != .Ok {
		return {}, info_fail
	}
	if rf := check_references(&p); rf.status != .Ok {
		return {}, rf
	}
	if vf := validate_streams(&p, a); vf.status != .Ok {
		return {}, vf
	}
	w := Walk {
		p = &p,
		a = a,
	}
	w.atts, _ = make([dynamic]Attachment, 0, 0, a)
	w.imgs, _ = make([dynamic]Image, 0, 0, a)
	w.last_key, _ = make([dynamic]u8, 0, 0, a)
	w.dests, _ = make([dynamic]u32, 0, 0, a)
	defer walk_destroy(&w)
	if wf := walk_document(&w, root); wf.status != .Ok {
		walk_discard(&w)
		return {}, wf
	}
	atts, aerr := slice.clone(w.atts[:], a)
	if aerr != nil {
		walk_discard(&w)
		return {}, Failure{status = .No_Memory}
	}
	imgs, ierr := slice.clone(w.imgs[:], a)
	if ierr != nil {
		delete(atts, a)
		walk_discard(&w)
		return {}, Failure{status = .No_Memory}
	}
	return Inspection{pages = int(w.pages), attachments = atts, images = imgs, allocator = a}, {}
}
