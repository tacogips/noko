package knowledge

import "core:mem"

// Authorized reads. Every result owns independent storage allocated with the
// caller's allocator and stays valid after the state is released. Access is
// applied before filtering, counting, paging or revealing any endpoint.

summary_release :: proc(m: ^Summary, a: mem.Allocator) {
	drop(m.library, a)
	drop(m.notebook, a)
	drop(m.topic, a)
	drop(m.title, a)
	tags_release(m.tags, a)
	for b in m.bindings {drop(b.media, a)}
	if len(m.bindings) > 0 {delete(m.bindings, a)}
	m^ = {}
}

page_release :: proc(p: ^Page, a: mem.Allocator) {
	for &r in p.rows {summary_release(&r, a)}
	if len(p.rows) > 0 {delete(p.rows, a)}
	p^ = {}
}

change_page_release :: proc(p: ^Change_Page, a: mem.Allocator) {
	for r in p.rows {
		drop(r.library, a)
		drop(r.notebook, a)
	}
	if len(p.rows) > 0 {delete(p.rows, a)}
	p^ = {}
}

tombstone_release :: proc(t: ^Tombstone, a: mem.Allocator) {
	drop(t.library, a)
	drop(t.notebook, a)
	drop(t.topic, a)
	t^ = {}
}

binding_row_release :: proc(b: ^Binding_Row, a: mem.Allocator) {
	drop(b.media, a)
	b^ = {}
}

@(private)
summary_make :: proc(s: ^State, n: ^Note, a: mem.Allocator) -> (m: Summary, ok: bool) {
	m = Summary {
		id         = n.id,
		has_topic  = n.has_topic,
		category   = n.category,
		provenance = n.provenance,
		read_only  = n.read_only,
		revision   = n.revision,
	}
	good := true
	m.library, good = dup(n.library, a)
	if good {m.notebook, good = dup(n.notebook, a)}
	if good {m.topic, good = dup(n.topic, a)}
	if good {m.title, good = dup(n.title, a)}
	if good {m.tags, good = tags_copy(n.tags, a)}
	count := 0
	first, _ := binding_slot(s, n.id, Content_ID{})
	for k := first; k < len(s.bindings) && s.bindings[k].note == n.id; k += 1 {count += 1}
	if good && count > 0 {
		rows, err := make([]Binding_Row, count, a)
		if err != .None {
			good = false
		} else {
			m.bindings = rows
			for i in 0 ..< count {
				b := s.bindings[first + i]
				media, mok := dup(b.media, a)
				m.bindings[i] = Binding_Row{b.digest, b.length, media}
				if !mok {
					m.bindings = m.bindings[:i + 1]
					good = false
					break
				}
			}
		}
	}
	if !good {
		summary_release(&m, a)
		return {}, false
	}
	return m, true
}

@(private)
matches :: proc(n: ^Note, f: Filter) -> bool {
	if l, ok := f.library.?; ok && n.library != l {return false}
	if b, ok := f.notebook.?; ok && n.notebook != b {return false}
	if c, ok := f.category.?; ok && n.category != c {return false}
	switch f.topic.kind {
	case .Any:
	case .Absent: if n.has_topic {return false}
	case .Exact: if !n.has_topic || n.topic != f.topic.topic {return false}
	}
	if t, ok := f.tag.?; ok {
		found := false
		for x in n.tags {
			if tag_equal(x, t) {
				found = true
				break
			}
		}
		if !found {return false}
	}
	return true
}

@(private)
filter_check :: proc(f: Filter) -> Reason {
	if u8(f.topic.kind) > u8(Filter_Topic_Kind.Exact) {return .Invalid}
	if c, ok := f.category.?; ok && u8(c) > u8(Category.Chat_Log) {return .Invalid_Category}
	if t, ok := f.tag.?; ok {
		if r := tag_check(t, true); r != .None {return r}
	}
	return .None
}

// List metadata in ascending identifier order. after is the last identifier of
// the previous page (zero for the first). Page.next is nonzero only when more
// rows follow.
list :: proc(s: ^State, grant: Grant, f: Filter, after: Note_ID, limit: int, a: mem.Allocator) -> (p: Page, why: Reason) {
	g := grant
	if !grant_usable(&g) {return {}, .Denied}
	if limit < 1 || limit > MAX_PAGE {return {}, .Invalid_Limit}
	if r := filter_check(f); r != .None {return {}, r}
	picked: [MAX_PAGE + 1]int
	count := 0
	start := note_slot(s, after)
	if start < len(s.notes) && s.notes[start].id == after {start += 1}
	for i := start; i < len(s.notes) && count <= limit; i += 1 {
		n := &s.notes[i]
		if !note_permits(&g, n, .List) || !matches(n, f) {continue}
		picked[count] = i
		count += 1
	}
	rows_n := min(count, limit)
	if rows_n == 0 {return {}, .None}
	rows, err := make([]Summary, rows_n, a)
	if err != .None {return {}, .Out_Of_Memory}
	for i in 0 ..< rows_n {
		m, ok := summary_make(s, &s.notes[picked[i]], a)
		if !ok {
			for k in 0 ..< i {summary_release(&rows[k], a)}
			delete(rows, a)
			return {}, .Out_Of_Memory
		}
		rows[i] = m
	}
	p.rows = rows
	if count > limit {p.next = rows[rows_n - 1].id}
	return p, .None
}

detail :: proc(s: ^State, grant: Grant, id: Note_ID, a: mem.Allocator) -> (m: Summary, why: Reason) {
	g := grant
	if !grant_usable(&g) {return {}, .Denied}
	i := find_note(s, id)
	if i < 0 {return {}, .Missing}
	if r := access(&g, &s.notes[i], .Read); r != .None {return {}, r}
	ok: bool
	m, ok = summary_make(s, &s.notes[i], a)
	if !ok {return {}, .Out_Of_Memory}
	return m, .None
}

// Outgoing edges by destination then kind. Destinations the grant cannot read
// are omitted as if absent.
outgoing :: proc(s: ^State, grant: Grant, id: Note_ID, a: mem.Allocator) -> (rows: []Edge_Row, why: Reason) {
	g := grant
	if !grant_usable(&g) {return nil, .Denied}
	i := find_note(s, id)
	if i < 0 {return nil, .Missing}
	if r := access(&g, &s.notes[i], .Read); r != .None {return nil, r}
	count := 0
	for e in s.edges {
		if e.src != id {continue}
		if j := find_note(s, e.dst); j >= 0 && note_permits(&g, &s.notes[j], .Read) {count += 1}
	}
	if count == 0 {return nil, .None}
	out, err := make([]Edge_Row, count, a)
	if err != .None {return nil, .Out_Of_Memory}
	k := 0
	for e in s.edges {
		if e.src != id {continue}
		if j := find_note(s, e.dst); j >= 0 && note_permits(&g, &s.notes[j], .Read) {
			out[k] = Edge_Row{e.dst, e.kind}
			k += 1
		}
	}
	return out, .None
}

// Markdown is never part of a listing. The caller names the live note and its
// current revision and needs the content permission.
read_markdown :: proc(s: ^State, grant: Grant, id: Note_ID, revision: u64, a: mem.Allocator) -> (text: string, why: Reason) {
	g := grant
	if !grant_usable(&g) {return "", .Denied}
	i := find_note(s, id)
	if i < 0 {return "", .Missing}
	n := &s.notes[i]
	if r := access(&g, n, .Read_Content); r != .None {return "", r}
	if revision != n.revision {return "", .Stale_Revision}
	out, ok := dup(n.markdown, a)
	if !ok {return "", .Out_Of_Memory}
	return out, .None
}

// The binding a content read may return bytes for. A digest alone grants
// nothing: the note, its current revision and the content permission decide.
binding_of :: proc(s: ^State, grant: Grant, id: Note_ID, revision: u64, digest: Content_ID, a: mem.Allocator) -> (row: Binding_Row, why: Reason) {
	g := grant
	if !grant_usable(&g) {return {}, .Denied}
	i := find_note(s, id)
	if i < 0 {return {}, .Missing}
	n := &s.notes[i]
	if r := access(&g, n, .Read_Content); r != .None {return {}, r}
	if revision != n.revision {return {}, .Stale_Revision}
	at, found := binding_slot(s, id, digest)
	if !found {return {}, .Missing}
	media, ok := dup(s.bindings[at].media, a)
	if !ok {return {}, .Out_Of_Memory}
	return Binding_Row{digest, s.bindings[at].length, media}, .None
}

// Scoped knowledge lookup by title slug. Ties resolve to the lowest
// identifier. A slug never identifies a write target.
find_by_title :: proc(s: ^State, grant: Grant, library, notebook: string, topic: Topic_Filter, title: string, a: mem.Allocator) -> (id: Note_ID, why: Reason) {
	g := grant
	if !grant_usable(&g) {return 0, .Denied}
	if u8(topic.kind) > u8(Filter_Topic_Kind.Exact) {return 0, .Invalid}
	if !utf8_clean(title, MAX_NAME * 4) {return 0, .Invalid_Text}
	want, ok := slug_of(title, a)
	if !ok {return 0, .Out_Of_Memory}
	defer drop(want, a)
	if len(want) == 0 {return 0, .Invalid_Text}
	f := Filter{library = library, notebook = notebook, category = Category.Knowledge, topic = topic}
	for &n in s.notes {
		if !note_permits(&g, &n, .List) || !matches(&n, f) {continue}
		if slug_matches(n.title, want) {return n.id, .None}
	}
	return 0, .Missing
}

// The whole change feed belongs to a store-wide indexing grant.
changes_since :: proc(s: ^State, grant: Grant, cursor: Cursor, limit: int, a: mem.Allocator) -> (p: Change_Page, why: Reason) {
	if !grant.indexing {return {}, .Denied}
	if limit < 1 || limit > MAX_PAGE {return {}, .Invalid_Limit}
	if u64(cursor) > u64(len(s.changes)) {return {}, .Invalid_Cursor}
	from := int(cursor)
	n := min(limit, len(s.changes) - from)
	p.next = cursor
	if n == 0 {return p, .None}
	rows, err := make([]Change_Row, n, a)
	if err != .None {return {}, .Out_Of_Memory}
	for i in 0 ..< n {
		c := s.changes[from + i]
		row := Change_Row{change = c}
		ok := true
		if c.kind == .Library || c.kind == .Notebook || c.kind == .Note {
			if c.library > 0 {row.library, ok = dup(s.libraries[c.library - 1], a)}
			if ok && c.notebook > 0 {row.notebook, ok = dup(s.notebooks[c.notebook - 1].name, a)}
		}
		rows[i] = row
		if !ok {
			for k in 0 ..= i {
				drop(rows[k].library, a)
				drop(rows[k].notebook, a)
			}
			delete(rows, a)
			return {}, .Out_Of_Memory
		}
	}
	p.rows = rows
	p.next = Cursor(rows[n - 1].change.seq)
	return p, .None
}

// The permanent scope of a deleted note for indexers.
tombstone_of :: proc(s: ^State, grant: Grant, id: Note_ID, a: mem.Allocator) -> (t: Tombstone, why: Reason) {
	if !grant.indexing {return {}, .Denied}
	i := find_tomb(s, id)
	if i < 0 {return {}, .Missing}
	src := s.tombs[i]
	t = Tombstone{id = src.id, has_topic = src.has_topic, revision = src.revision}
	ok := true
	t.library, ok = dup(src.library, a)
	if ok {t.notebook, ok = dup(src.notebook, a)}
	if ok {t.topic, ok = dup(src.topic, a)}
	if !ok {
		tombstone_release(&t, a)
		return {}, .Out_Of_Memory
	}
	return t, .None
}
