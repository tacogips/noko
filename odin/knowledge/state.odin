package knowledge

import "core:mem"

// Exact encoded sizes. The store codec writes precisely these byte counts and
// the domain preflights the 64 MiB image bound with them.
HEADER_BYTES :: 8 + 8 + 7 * 4
CHECKSUM_BYTES :: 32
EDGE_BYTES :: 17
CHANGE_BYTES :: 83

state_init :: proc(a: mem.Allocator) -> State {
	return State {
		allocator = a,
		libraries = make([dynamic]string, a),
		notebooks = make([dynamic]Notebook, a),
		notes = make([dynamic]Note, a),
		tombs = make([dynamic]Tombstone, a),
		edges = make([dynamic]Edge, a),
		bindings = make([dynamic]Binding, a),
		changes = make([dynamic]Change, a),
	}
}

note_release :: proc(n: ^Note, a: mem.Allocator) {
	drop(n.library, a)
	drop(n.notebook, a)
	drop(n.topic, a)
	drop(n.title, a)
	drop(n.markdown, a)
	tags_release(n.tags, a)
	n^ = {}
}

state_release :: proc(s: ^State) {
	a := s.allocator
	for &n in s.notes {note_release(&n, a)}
	for &t in s.tombs {
		drop(t.library, a)
		drop(t.notebook, a)
		drop(t.topic, a)
	}
	for l in s.libraries {drop(l, a)}
	for n in s.notebooks {drop(n.name, a)}
	for b in s.bindings {drop(b.media, a)}
	delete(s.libraries)
	delete(s.notebooks)
	delete(s.notes)
	delete(s.tombs)
	delete(s.edges)
	delete(s.bindings)
	delete(s.changes)
	s^ = {}
}

succ :: proc(v: u64) -> (u64, bool) {
	if v == max(u64) {return 0, false}
	return v + 1, true
}

find_note :: proc(s: ^State, id: Note_ID) -> int {
	lo, hi := 0, len(s.notes)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case s.notes[mid].id == id: return mid
		case s.notes[mid].id < id: lo = mid + 1
		case: hi = mid
		}
	}
	return -1
}

// Insertion point that keeps the table ascending.
note_slot :: proc(s: ^State, id: Note_ID) -> int {
	lo, hi := 0, len(s.notes)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if s.notes[mid].id < id {lo = mid + 1} else {hi = mid}
	}
	return lo
}

find_tomb :: proc(s: ^State, id: Note_ID) -> int {
	lo, hi := 0, len(s.tombs)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		switch {
		case s.tombs[mid].id == id: return mid
		case s.tombs[mid].id < id: lo = mid + 1
		case: hi = mid
		}
	}
	return -1
}

tomb_slot :: proc(s: ^State, id: Note_ID) -> int {
	lo, hi := 0, len(s.tombs)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if s.tombs[mid].id < id {lo = mid + 1} else {hi = mid}
	}
	return lo
}

find_library :: proc(s: ^State, name: string) -> int {
	for l, i in s.libraries {
		if l == name {return i}
	}
	return -1
}

find_notebook :: proc(s: ^State, library: string, name: string) -> int {
	li := find_library(s, library)
	if li < 0 {return -1}
	for n, i in s.notebooks {
		if int(n.library) == li && n.name == name {return i}
	}
	return -1
}

edge_less :: proc(a, b: Edge) -> bool {
	if a.src != b.src {return a.src < b.src}
	if a.dst != b.dst {return a.dst < b.dst}
	return a.kind < b.kind
}

edge_slot :: proc(s: ^State, e: Edge) -> (idx: int, found: bool) {
	lo, hi := 0, len(s.edges)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if edge_less(s.edges[mid], e) {lo = mid + 1} else {hi = mid}
	}
	return lo, lo < len(s.edges) && s.edges[lo] == e
}

digest_less :: proc(a, b: Content_ID) -> bool {
	x, y := a, b
	for i in 0 ..< len(x) {
		if x[i] != y[i] {return x[i] < y[i]}
	}
	return false
}

binding_slot :: proc(s: ^State, note: Note_ID, digest: Content_ID) -> (idx: int, found: bool) {
	less :: proc(row: Binding, owner: Note_ID, d: Content_ID) -> bool {
		if row.note != owner {return row.note < owner}
		return digest_less(row.digest, d)
	}
	lo, hi := 0, len(s.bindings)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if less(s.bindings[mid], note, digest) {lo = mid + 1} else {hi = mid}
	}
	return lo, lo < len(s.bindings) && s.bindings[lo].note == note && s.bindings[lo].digest == digest
}

note_bytes :: proc(n: ^Note) -> int {
	size := 8 + 4 + 1 + 3 + 8 + 4 + len(n.markdown) + 1
	if n.has_topic {size += 2 + len(n.topic)}
	for t in n.tags {size += 1 + 1 + len(t.custom) + 2 + len(t.value)}
	return size
}

tomb_bytes :: proc(t: ^Tombstone) -> int {
	size := 8 + 4 + 1 + 8
	if t.has_topic {size += 2 + len(t.topic)}
	return size
}

binding_bytes :: proc(b: ^Binding) -> int {
	return 8 + 32 + 8 + 1 + len(b.media)
}

image_size :: proc(s: ^State) -> int {
	size := HEADER_BYTES + CHECKSUM_BYTES
	for l in s.libraries {size += 2 + len(l)}
	for n in s.notebooks {size += 4 + 2 + len(n.name)}
	for &n in s.notes {size += note_bytes(&n)}
	for &t in s.tombs {size += tomb_bytes(&t)}
	size += len(s.edges) * EDGE_BYTES
	for &b in s.bindings {size += binding_bytes(&b)}
	size += len(s.changes) * CHANGE_BYTES
	return size
}

media_valid :: proc(media: string) -> bool {
	if len(media) < 3 || len(media) > MAX_MEDIA {return false}
	slash := 0
	for c in transmute([]u8)media {
		if c <= 0x20 || c >= 0x7F {return false}
		if c == '/' {slash += 1}
	}
	return slash == 1 && media[0] != '/' && media[len(media) - 1] != '/'
}

// Complete semantic consistency check of a decoded image: bounds, ordering,
// references, counters and the change feed. Fails closed.
state_check :: proc(s: ^State) -> Reason {
	if len(s.notes) + len(s.tombs) > MAX_IDS || len(s.edges) > MAX_EDGES || len(s.bindings) > MAX_BINDINGS {return .Corrupt}
	if len(s.changes) > MAX_CHANGES || len(s.libraries) > MAX_CONTAINERS || len(s.notebooks) > MAX_CONTAINERS {return .Corrupt}
	for l, i in s.libraries {
		if !name_valid(l) {return .Corrupt}
		for k in 0 ..< i {
			if s.libraries[k] == l {return .Corrupt}
		}
	}
	for n, i in s.notebooks {
		if !name_valid(n.name) || int(n.library) >= len(s.libraries) {return .Corrupt}
		for k in 0 ..< i {
			if s.notebooks[k].library == n.library && s.notebooks[k].name == n.name {return .Corrupt}
		}
	}
	prev := Note_ID(0)
	for &n in s.notes {
		if n.id <= prev || n.revision == 0 || find_notebook(s, n.library, n.notebook) < 0 {return .Corrupt}
		prev = n.id
		if u8(n.category) > u8(Category.Chat_Log) || u8(n.provenance) > u8(Provenance.System) {return .Corrupt}
		if n.has_topic != (len(n.topic) > 0) {return .Corrupt}
		if n.has_topic && topic_check(n.topic, true) != .None {return .Corrupt}
		if !utf8_clean(n.markdown, MAX_MARKDOWN) || redact_pass(n.markdown, nil) != len(n.markdown) {return .Corrupt}
		if derive_title(n.markdown) != n.title {return .Corrupt}
		if len(n.tags) > MAX_TAGS {return .Corrupt}
		for t, k in n.tags {
			if tag_check(t, true) != .None {return .Corrupt}
			if k > 0 && !tag_less(n.tags[k - 1], t) {return .Corrupt}
		}
	}
	prev = 0
	for &t in s.tombs {
		if t.id <= prev || t.revision < 2 || find_note(s, t.id) >= 0 || find_notebook(s, t.library, t.notebook) < 0 {return .Corrupt}
		prev = t.id
		if t.has_topic != (len(t.topic) > 0) {return .Corrupt}
	}
	for e, i in s.edges {
		if e.src == e.dst || u8(e.kind) > u8(Edge_Kind.Derived_From) {return .Corrupt}
		if find_note(s, e.src) < 0 || find_note(s, e.dst) < 0 {return .Corrupt}
		if i > 0 && !edge_less(s.edges[i - 1], e) {return .Corrupt}
	}
	for b, i in s.bindings {
		if find_note(s, b.note) < 0 || !media_valid(b.media) || b.length > MAX_ATTACHMENT {return .Corrupt}
		if i > 0 {
			p := s.bindings[i - 1]
			if p.note > b.note || (p.note == b.note && !digest_less(p.digest, b.digest)) {return .Corrupt}
		}
	}
	last := u64(0)
	for c, i in s.changes {
		if c.seq != u64(i + 1) || c.version == 0 || c.version < last || c.version > s.version {return .Corrupt}
		if u8(c.kind) > u8(Change_Kind.Binding) || u8(c.op) > u8(Change_Op.Delete) || u8(c.edge) > u8(Edge_Kind.Derived_From) {return .Corrupt}
		if int(c.library) > len(s.libraries) || int(c.notebook) > len(s.notebooks) {return .Corrupt}
		last = c.version
	}
	if last != s.version {return .Corrupt}
	if image_size(s) > MAX_IMAGE {return .Corrupt}
	return .None
}
