// Durable image codec and Darwin storage for the knowledge store. The pure
// domain lives in odin/knowledge; this package adds only bytes and private files.
package knowledgestore

import kn ".."
import "core:crypto/sha2"
import "core:mem"

MAGIC :: "NKKN0001"

// Smallest encoded size of each row kind, matching the fixed parts of
// kn.note_bytes, kn.tomb_bytes and kn.binding_bytes. They bound row counts
// against the data length before anything is allocated.
@(private)
LIBRARY_FIXED_BYTES :: 2
@(private)
NOTEBOOK_FIXED_BYTES :: 4 + 2
@(private)
NOTE_FIXED_BYTES :: 8 + 4 + 1 + 3 + 8 + 4 + 1
@(private)
TOMB_FIXED_BYTES :: 8 + 4 + 1 + 8
@(private)
BINDING_FIXED_BYTES :: 8 + 32 + 8 + 1

@(private)
Reader :: struct {
	data: []u8,
	at:   int,
	bad:  bool,
}

@(private)
take :: proc(r: ^Reader, n: int) -> []u8 {
	if r.bad || n < 0 || n > len(r.data) - r.at {
		r.bad = true
		return nil
	}
	out := r.data[r.at:r.at + n]
	r.at += n
	return out
}

@(private)
get_uint :: proc(r: ^Reader, width: int) -> u64 {
	b := take(r, width)
	if b == nil {return 0}
	v: u64
	for i in 0 ..< width {v |= u64(b[i]) << (8 * u64(i))}
	return v
}

// Length-prefixed text is checked against its bound before any allocation.
@(private)
get_text :: proc(r: ^Reader, width: int, max: int, a: mem.Allocator) -> (s: string, why: kn.Reason) {
	n := int(get_uint(r, width))
	if r.bad || n > max {return "", .Corrupt}
	b := take(r, n)
	if r.bad {return "", .Corrupt}
	out, ok := kn.dup(string(b), a)
	if !ok {return "", .Out_Of_Memory}
	return out, .None
}

// One note row. On any failure the partly built row is released here, so the
// caller only releases the state.
@(private)
decode_note :: proc(r: ^Reader, s: ^kn.State, a: mem.Allocator) -> (out: kn.Note, why: kn.Reason) {
	n: kn.Note
	defer if why != .None {kn.note_release(&n, a)}
	n.id = kn.Note_ID(get_uint(r, 8))
	nbi := int(get_uint(r, 4))
	flag := get_uint(r, 1)
	if r.bad || nbi >= len(s.notebooks) || flag > 1 {return {}, .Corrupt}
	n.has_topic = flag == 1
	if n.has_topic {
		n.topic = get_text(r, 2, kn.MAX_TOPIC, a) or_return
	}
	n.category = kn.Category(get_uint(r, 1))
	n.provenance = kn.Provenance(get_uint(r, 1))
	read_only := get_uint(r, 1)
	n.revision = get_uint(r, 8)
	if r.bad || read_only > 1 {return {}, .Corrupt}
	n.read_only = read_only == 1
	n.markdown = get_text(r, 4, kn.MAX_MARKDOWN, a) or_return
	ntags := int(get_uint(r, 1))
	if r.bad || ntags > kn.MAX_TAGS {return {}, .Corrupt}
	if ntags > 0 {
		tags, err := make([]kn.Tag, ntags, a)
		if err != .None {return {}, .Out_Of_Memory}
		n.tags = tags // zeroed rows release as empty until filled
		for &tag in n.tags {
			class := get_uint(r, 1)
			custom, custom_why := get_text(r, 1, kn.MAX_CUSTOM_CLASS, a)
			value, value_why := get_text(r, 2, kn.MAX_NAME, a)
			tag = kn.Tag{kn.Tag_Class(class), custom, value}
			if custom_why == .Out_Of_Memory || value_why == .Out_Of_Memory {return {}, .Out_Of_Memory}
			if custom_why != .None || value_why != .None || r.bad {return {}, .Corrupt}
		}
	}
	ok: bool
	n.library, ok = kn.dup(s.libraries[s.notebooks[nbi].library], a)
	if ok {n.notebook, ok = kn.dup(s.notebooks[nbi].name, a)}
	if ok {n.title, ok = kn.dup(kn.derive_title(n.markdown), a)}
	if !ok {return {}, .Out_Of_Memory}
	return n, .None
}

// One tombstone row, released on failure like decode_note.
@(private)
decode_tombstone :: proc(r: ^Reader, s: ^kn.State, a: mem.Allocator) -> (out: kn.Tombstone, why: kn.Reason) {
	t: kn.Tombstone
	defer if why != .None {kn.tombstone_release(&t, a)}
	t.id = kn.Note_ID(get_uint(r, 8))
	nbi := int(get_uint(r, 4))
	flag := get_uint(r, 1)
	if r.bad || nbi >= len(s.notebooks) || flag > 1 {return {}, .Corrupt}
	t.has_topic = flag == 1
	if t.has_topic {
		t.topic = get_text(r, 2, kn.MAX_TOPIC, a) or_return
	}
	t.revision = get_uint(r, 8)
	library := int(s.notebooks[nbi].library)
	if r.bad || library >= len(s.libraries) {return {}, .Corrupt}
	ok: bool
	t.library, ok = kn.dup(s.libraries[library], a)
	if ok {t.notebook, ok = kn.dup(s.notebooks[nbi].name, a)}
	if !ok {return {}, .Out_Of_Memory}
	return t, .None
}

decode :: proc(data: []u8, a := context.allocator) -> (s: kn.State, why: kn.Reason) {
	if len(data) > kn.MAX_IMAGE || len(data) < kn.HEADER_BYTES + kn.CHECKSUM_BYTES {return {}, .Corrupt}
	body := data[:len(data) - kn.CHECKSUM_BYTES]
	sum := kn.content_id_of(body)
	if string(sum[:]) != string(data[len(body):]) {return {}, .Corrupt}
	r := Reader{data = body}
	magic := take(&r, len(MAGIC))
	if magic == nil || string(magic) != MAGIC {return {}, .Corrupt}
	version := get_uint(&r, 8)
	counts: [7]int
	for i in 0 ..< 7 {counts[i] = int(get_uint(&r, 4))}
	if r.bad {return {}, .Corrupt}
	nl, nn, nk, nt, ne, nb, nc := counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], counts[6]
	if nk + nt > kn.MAX_IDS || ne > kn.MAX_EDGES || nb > kn.MAX_BINDINGS || nc > kn.MAX_CHANGES || nl > kn.MAX_CONTAINERS || nn > kn.MAX_CONTAINERS {return {}, .Corrupt}
	// Every row needs at least its fixed bytes, so counts cannot outrun the data.
	fixed := nl * LIBRARY_FIXED_BYTES + nn * NOTEBOOK_FIXED_BYTES + nk * NOTE_FIXED_BYTES + nt * TOMB_FIXED_BYTES
	fixed += ne * kn.EDGE_BYTES + nb * BINDING_FIXED_BYTES + nc * kn.CHANGE_BYTES
	if fixed > len(body) {return {}, .Corrupt}

	s = kn.state_init(a)
	s.version = version
	failed :: proc(state: ^kn.State, reason: kn.Reason) -> (kn.State, kn.Reason) {
		kn.state_release(state)
		return {}, reason
	}
	context.allocator = a
	if reserve(&s.libraries, nl) != .None || reserve(&s.notebooks, nn) != .None || reserve(&s.notes, nk) != .None ||
	   reserve(&s.tombs, nt) != .None || reserve(&s.edges, ne) != .None || reserve(&s.bindings, nb) != .None ||
	   reserve(&s.changes, nc) != .None {
		return failed(&s, .Out_Of_Memory)
	}
	for _ in 0 ..< nl {
		name, rc := get_text(&r, 2, kn.MAX_NAME, a)
		if rc != .None {return failed(&s, rc)}
		append(&s.libraries, name)
	}
	for _ in 0 ..< nn {
		lib := int(get_uint(&r, 4))
		name, rc := get_text(&r, 2, kn.MAX_NAME, a)
		if rc != .None {return failed(&s, rc)}
		if lib >= len(s.libraries) {
			kn.drop(name, a)
			return failed(&s, .Corrupt)
		}
		append(&s.notebooks, kn.Notebook{u32(lib), name})
	}
	for _ in 0 ..< nk {
		n, rc := decode_note(&r, &s, a)
		if rc != .None {return failed(&s, rc)}
		append(&s.notes, n)
	}
	for _ in 0 ..< nt {
		t, rc := decode_tombstone(&r, &s, a)
		if rc != .None {return failed(&s, rc)}
		append(&s.tombs, t)
	}
	for _ in 0 ..< ne {
		e := kn.Edge{kn.Note_ID(get_uint(&r, 8)), kn.Note_ID(get_uint(&r, 8)), kn.Edge_Kind(get_uint(&r, 1))}
		if r.bad {return failed(&s, .Corrupt)}
		append(&s.edges, e)
	}
	for _ in 0 ..< nb {
		b: kn.Binding
		b.note = kn.Note_ID(get_uint(&r, 8))
		d := take(&r, 32)
		b.length = get_uint(&r, 8)
		if r.bad {return failed(&s, .Corrupt)}
		copy(b.digest[:], d)
		rc: kn.Reason
		b.media, rc = get_text(&r, 1, kn.MAX_MEDIA, a)
		if rc != .None {return failed(&s, rc)}
		append(&s.bindings, b)
	}
	for _ in 0 ..< nc {
		c: kn.Change
		c.seq = get_uint(&r, 8)
		c.version = get_uint(&r, 8)
		c.kind = kn.Change_Kind(get_uint(&r, 1))
		c.op = kn.Change_Op(get_uint(&r, 1))
		c.note = kn.Note_ID(get_uint(&r, 8))
		c.peer = kn.Note_ID(get_uint(&r, 8))
		c.edge = kn.Edge_Kind(get_uint(&r, 1))
		c.revision = get_uint(&r, 8)
		d := take(&r, 32)
		c.library = u32(get_uint(&r, 4))
		c.notebook = u32(get_uint(&r, 4))
		if r.bad {return failed(&s, .Corrupt)}
		copy(c.digest[:], d)
		append(&s.changes, c)
	}
	if r.bad || r.at != len(body) {return failed(&s, .Corrupt)}
	if kn.state_check(&s) != .None {return failed(&s, .Corrupt)}
	return s, .None
}

@(private)
put :: proc(out: []u8, at: ^int, v: u64, width: int) {
	for i in 0 ..< width {out[at^ + i] = u8(v >> (8 * u64(i)))}
	at^ += width
}

@(private)
bit :: proc(b: bool) -> u64 {
	if b {return 1}
	return 0
}

@(private)
put_text :: proc(out: []u8, at: ^int, width: int, text: string) {
	put(out, at, u64(len(text)), width)
	copy(out[at^:], text)
	at^ += len(text)
}

// Exact bytes of a complete image, checksum included.
encode :: proc(s: ^kn.State, a := context.allocator) -> (out: []u8, why: kn.Reason) {
	size := kn.image_size(s)
	if size > kn.MAX_IMAGE {return nil, .Overflow}
	buf, err := make([]u8, size, a)
	if err != .None {return nil, .Out_Of_Memory}
	at := 0
	copy(buf, MAGIC)
	at += len(MAGIC)
	put(buf, &at, s.version, 8)
	put(buf, &at, u64(len(s.libraries)), 4)
	put(buf, &at, u64(len(s.notebooks)), 4)
	put(buf, &at, u64(len(s.notes)), 4)
	put(buf, &at, u64(len(s.tombs)), 4)
	put(buf, &at, u64(len(s.edges)), 4)
	put(buf, &at, u64(len(s.bindings)), 4)
	put(buf, &at, u64(len(s.changes)), 4)
	for l in s.libraries {put_text(buf, &at, 2, l)}
	for n in s.notebooks {
		put(buf, &at, u64(n.library), 4)
		put_text(buf, &at, 2, n.name)
	}
	for &n in s.notes {
		put(buf, &at, u64(n.id), 8)
		put(buf, &at, u64(kn.find_notebook(s, n.library, n.notebook)), 4)
		put(buf, &at, bit(n.has_topic), 1)
		if n.has_topic {put_text(buf, &at, 2, n.topic)}
		put(buf, &at, u64(n.category), 1)
		put(buf, &at, u64(n.provenance), 1)
		put(buf, &at, bit(n.read_only), 1)
		put(buf, &at, n.revision, 8)
		put_text(buf, &at, 4, n.markdown)
		put(buf, &at, u64(len(n.tags)), 1)
		for t in n.tags {
			put(buf, &at, u64(t.class), 1)
			put_text(buf, &at, 1, t.custom)
			put_text(buf, &at, 2, t.value)
		}
	}
	for &t in s.tombs {
		put(buf, &at, u64(t.id), 8)
		put(buf, &at, u64(kn.find_notebook(s, t.library, t.notebook)), 4)
		put(buf, &at, bit(t.has_topic), 1)
		if t.has_topic {put_text(buf, &at, 2, t.topic)}
		put(buf, &at, t.revision, 8)
	}
	for e in s.edges {
		put(buf, &at, u64(e.src), 8)
		put(buf, &at, u64(e.dst), 8)
		put(buf, &at, u64(e.kind), 1)
	}
	for &b in s.bindings {
		put(buf, &at, u64(b.note), 8)
		copy(buf[at:], b.digest[:])
		at += 32
		put(buf, &at, b.length, 8)
		put_text(buf, &at, 1, b.media)
	}
	for &c in s.changes {
		put(buf, &at, c.seq, 8)
		put(buf, &at, c.version, 8)
		put(buf, &at, u64(c.kind), 1)
		put(buf, &at, u64(c.op), 1)
		put(buf, &at, u64(c.note), 8)
		put(buf, &at, u64(c.peer), 8)
		put(buf, &at, u64(c.edge), 1)
		put(buf, &at, c.revision, 8)
		copy(buf[at:], c.digest[:])
		at += 32
		put(buf, &at, u64(c.library), 4)
		put(buf, &at, u64(c.notebook), 4)
	}
	if at != size - kn.CHECKSUM_BYTES {
		delete(buf, a)
		return nil, .Corrupt
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:at])
	sha2.final(&ctx, buf[at:])
	return buf, .None
}
