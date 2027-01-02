package knowledge

@(private)
fail :: proc(r: Reason) -> Result {
	return Result{reason = r}
}

// Whether the grant permits op on exactly this scope. A nil topic means a
// topicless note and nothing else.
permits :: proc(g: ^Grant, op: Operation, library, notebook: string, has_topic: bool, topic: string) -> bool {
	if op not_in g.ops {return false}
	for sc in g.scopes {
		if sc.library != library || sc.notebook != notebook {continue}
		t, has := sc.topic.?
		if has == has_topic && (!has || t == topic) {return true}
	}
	return false
}

note_permits :: proc(g: ^Grant, n: ^Note, op: Operation) -> bool {
	return permits(g, op, n.library, n.notebook, n.has_topic, n.topic)
}

// A note the grant cannot read is indistinguishable from an absent one.
@(private)
access :: proc(g: ^Grant, n: ^Note, op: Operation) -> Reason {
	if !note_permits(g, n, .Read) {return .Missing}
	if op != .Read && !note_permits(g, n, op) {return .Denied}
	return .None
}

// Immutable material and other actors' notes are not changed by regular
// commands. There is deliberately no override.
@(private)
writable :: proc(g: ^Grant, n: ^Note) -> Reason {
	if n.provenance == .System || n.read_only || n.category == .Chat_Log {return .Protected}
	if g.actor == .AI && n.provenance == .User {return .Denied}
	return .None
}

grant_usable :: proc(g: ^Grant) -> bool {
	return u8(g.actor) <= u8(Actor.AI) && g.ops != {} && len(g.scopes) > 0
}

@(private)
push_change :: proc(s: ^State, version: u64, c: Change) {
	row := c
	row.seq = u64(len(s.changes)) + 1
	row.version = version
	append(&s.changes, row)
}

@(private)
remove_at :: proc(arr: ^[dynamic]$T, idx: int) {
	for i in idx ..< len(arr^) - 1 {arr^[i] = arr^[i + 1]}
	pop(arr)
}

@(private)
insert_at :: proc(arr: ^[dynamic]$T, idx: int, v: T) {
	append(arr, v) // capacity is reserved by the caller
	for i := len(arr^) - 1; i > idx; i -= 1 {arr^[i] = arr^[i - 1]}
	arr^[idx] = v
}

@(private)
size_ok :: proc(s: ^State, delta: int) -> bool {
	return image_size(s) + delta <= MAX_IMAGE
}

// Apply one regular command to the state. The expected store version is
// checked first and a rejection of any kind leaves the state untouched.
apply :: proc(s: ^State, expected_version: u64, grant: Grant, cmd: Command) -> Result {
	g := grant
	if !grant_usable(&g) {return fail(.Denied)}
	when MUTANT != "stale_bypass" {
		if expected_version != s.version {return fail(.Stale_Version)}
	}
	switch c in cmd {
	case Create: return do_create(s, &g, c)
	case Edit: return do_edit(s, &g, c)
	case Delete: return do_delete(s, &g, c)
	case Attach: return do_attach(s, &g, c)
	case Link: return do_link(s, &g, c)
	}
	return fail(.Invalid)
}

@(private)
Insert :: struct {
	id:         Note_ID,
	library:    string,
	notebook:   string,
	topic:      Maybe(string),
	category:   Category,
	provenance: Provenance,
	read_only:  bool,
	tags:       []Tag,
	markdown:   string,
	trusted:    bool,
}

@(private)
do_create :: proc(s: ^State, g: ^Grant, c: Create) -> Result {
	t, has := c.topic.?
	if !permits(g, .Create, c.library, c.notebook, has, t) {return fail(.Denied)}
	if u8(c.category) > u8(Category.Chat_Log) {return fail(.Invalid_Category)}
	if c.category == .Chat_Log {return fail(.Protected)}
	if c.expected_revision != 0 {return fail(.Stale_Revision)}
	prov := Provenance.User if g.actor == .User else Provenance.AI
	return insert_note(s, Insert{c.id, c.library, c.notebook, c.topic, c.category, prov, false, c.tags, c.markdown, false})
}

// Trusted seeding of System material, separate from regular commands.
apply_ingest :: proc(s: ^State, expected_version: u64, sys: System_Grant, ing: Ingest) -> Result {
	if !sys.trusted {return fail(.Denied)}
	if expected_version != s.version {return fail(.Stale_Version)}
	ro := ing.read_only || ing.category == .Chat_Log
	return insert_note(s, Insert{ing.id, ing.library, ing.notebook, ing.topic, ing.category, .System, ro, ing.tags, ing.markdown, true})
}

@(private)
insert_note :: proc(s: ^State, p: Insert) -> Result {
	a := s.allocator
	if p.id == 0 {return fail(.Invalid_ID)}
	if u8(p.category) > u8(Category.Chat_Log) {return fail(.Invalid_Category)}
	if !name_valid(p.library) || !name_valid(p.notebook) {return fail(.Invalid_Text)}
	topic, has_topic := p.topic.?
	if has_topic {
		if r := topic_check(topic, p.trusted); r != .None {return fail(r)}
	}
	if find_note(s, p.id) >= 0 {return fail(.Exists)}
	if find_tomb(s, p.id) >= 0 {return fail(.Tombstoned)}
	if len(s.notes) + len(s.tombs) + 1 > MAX_IDS {return fail(.Table_Full)}
	nv, vok := succ(s.version)
	if !vok {return fail(.Overflow)}

	tags, trc := tags_clone(p.tags, a, p.trusted)
	if trc != .None {return fail(trc)}
	md, mrc := markdown_prepare(p.markdown, a)
	if mrc != .None {
		tags_release(tags, a)
		return fail(mrc)
	}
	n := Note {
		id         = p.id,
		category   = p.category,
		provenance = p.provenance,
		read_only  = p.read_only,
		revision   = 1,
		markdown   = md,
		tags       = tags,
		has_topic  = has_topic,
	}
	ok := true
	n.title, ok = dup(derive_title(md), a)
	if ok {n.library, ok = dup(p.library, a)}
	if ok {n.notebook, ok = dup(p.notebook, a)}
	if ok && has_topic {n.topic, ok = dup(topic, a)}
	if !ok {
		note_release(&n, a)
		return fail(.Out_Of_Memory)
	}

	li := find_library(s, p.library)
	new_lib := li < 0
	ni := -1
	if !new_lib {ni = find_notebook(s, p.library, p.notebook)}
	new_nb := ni < 0
	lib_name, nb_name: string
	k := 1
	delta := note_bytes(&n)
	if new_lib {
		k += 1
		delta += 2 + len(p.library)
	}
	if new_nb {
		k += 1
		delta += 6 + len(p.notebook)
	}
	delta += k * CHANGE_BYTES
	reason := Reason.None
	switch {
	case new_lib && len(s.libraries) + 1 > MAX_CONTAINERS: reason = .Table_Full
	case new_nb && len(s.notebooks) + 1 > MAX_CONTAINERS: reason = .Table_Full
	case len(s.changes) + k > MAX_CHANGES: reason = .Table_Full
	case !size_ok(s, delta): reason = .Table_Full
	}
	if reason == .None && new_lib {
		lib_name, ok = dup(p.library, a)
	}
	if reason == .None && ok && new_nb {
		nb_name, ok = dup(p.notebook, a)
	}
	if reason == .None && !ok {reason = .Out_Of_Memory}
	if reason == .None {
		if reserve(&s.notes, len(s.notes) + 1) != .None || reserve(&s.changes, len(s.changes) + k) != .None {reason = .Out_Of_Memory}
		if new_lib && reserve(&s.libraries, len(s.libraries) + 1) != .None {reason = .Out_Of_Memory}
		if new_nb && reserve(&s.notebooks, len(s.notebooks) + 1) != .None {reason = .Out_Of_Memory}
	}
	if reason != .None {
		note_release(&n, a)
		drop(lib_name, a)
		drop(nb_name, a)
		return fail(reason)
	}

	if new_lib {
		li = len(s.libraries)
		append(&s.libraries, lib_name)
		push_change(s, nv, Change{kind = .Library, op = .Put, library = u32(li + 1)})
	}
	if new_nb {
		ni = len(s.notebooks)
		append(&s.notebooks, Notebook{u32(li), nb_name})
		push_change(s, nv, Change{kind = .Notebook, op = .Put, library = u32(li + 1), notebook = u32(ni + 1)})
	}
	insert_at(&s.notes, note_slot(s, n.id), n)
	push_change(s, nv, Change{kind = .Note, op = .Put, note = n.id, revision = 1, library = u32(li + 1), notebook = u32(ni + 1)})
	s.version = nv
	return Result{changed = true, version = nv, id = n.id, revision = 1}
}

@(private)
do_edit :: proc(s: ^State, g: ^Grant, c: Edit) -> Result {
	a := s.allocator
	if c.id == 0 {return fail(.Invalid_ID)}
	i := find_note(s, c.id)
	if i < 0 {return fail(.Missing)}
	n := &s.notes[i]
	if r := access(g, n, .Edit); r != .None {return fail(r)}
	if r := writable(g, n); r != .None {return fail(r)}
	when MUTANT == "drop_on_reject" {
		// Seeded defect: a stale update loses the document it refused to change.
		if c.expected_revision != n.revision {
			note_release(n, a)
			remove_at(&s.notes, i)
			return fail(.Stale_Revision)
		}
	}
	when MUTANT != "stale_revision" {
		if c.expected_revision != n.revision {return fail(.Stale_Revision)}
	}
	topic, has_topic := c.topic.?
	if has_topic {
		if r := topic_check(topic); r != .None {return fail(r)}
	}
	if !permits(g, .Edit, n.library, n.notebook, has_topic, topic) {return fail(.Denied)}
	rev, rok := succ(n.revision)
	nv, vok := succ(s.version)
	if !rok || !vok {return fail(.Overflow)}
	if len(s.changes) + 1 > MAX_CHANGES {return fail(.Table_Full)}

	tags, trc := tags_clone(c.tags, a)
	if trc != .None {return fail(trc)}
	md, mrc := markdown_prepare(c.markdown, a)
	if mrc != .None {
		tags_release(tags, a)
		return fail(mrc)
	}
	next := n^
	next.tags, next.markdown, next.has_topic, next.revision = tags, md, has_topic, rev
	next.topic = ""
	ok := true
	next.title, ok = dup(derive_title(md), a)
	if ok && has_topic {next.topic, ok = dup(topic, a)}
	reason := Reason.None
	if !ok {
		reason = .Out_Of_Memory
	} else if !size_ok(s, note_bytes(&next) - note_bytes(n) + CHANGE_BYTES) {
		reason = .Table_Full
	} else if reserve(&s.changes, len(s.changes) + 1) != .None {
		reason = .Out_Of_Memory
	}
	if reason != .None {
		drop(next.title, a)
		drop(next.topic, a)
		drop(md, a)
		tags_release(tags, a)
		return fail(reason)
	}
	drop(n.title, a)
	drop(n.topic, a)
	drop(n.markdown, a)
	tags_release(n.tags, a)
	n^ = next
	li, ni := find_library(s, n.library), find_notebook(s, n.library, n.notebook)
	push_change(s, nv, Change{kind = .Note, op = .Put, note = n.id, revision = rev, library = u32(li + 1), notebook = u32(ni + 1)})
	s.version = nv
	return Result{changed = true, version = nv, id = n.id, revision = rev}
}

@(private)
do_delete :: proc(s: ^State, g: ^Grant, c: Delete) -> Result {
	a := s.allocator
	if c.id == 0 {return fail(.Invalid_ID)}
	i := find_note(s, c.id)
	if i < 0 {return fail(.Missing)}
	n := &s.notes[i]
	if r := access(g, n, .Delete); r != .None {return fail(r)}
	if r := writable(g, n); r != .None {return fail(r)}
	if c.expected_revision != n.revision {return fail(.Stale_Revision)}
	rev, rok := succ(n.revision)
	nv, vok := succ(s.version)
	if !rok || !vok {return fail(.Overflow)}

	edges, binds := 0, 0
	delta := 0
	for e in s.edges {
		if e.src == n.id || e.dst == n.id {edges += 1}
	}
	for &b in s.bindings {
		if b.note == n.id {
			binds += 1
			delta -= binding_bytes(&b)
		}
	}
	k := edges + binds + 1
	if len(s.changes) + k > MAX_CHANGES {return fail(.Table_Full)}
	tomb := Tombstone{id = n.id, has_topic = n.has_topic, revision = rev}
	ok := true
	tomb.library, ok = dup(n.library, a)
	if ok {tomb.notebook, ok = dup(n.notebook, a)}
	if ok && n.has_topic {tomb.topic, ok = dup(n.topic, a)}
	delta += tomb_bytes(&tomb) - note_bytes(n) - edges * EDGE_BYTES + k * CHANGE_BYTES
	reason := Reason.None
	if !ok {
		reason = .Out_Of_Memory
	} else if !size_ok(s, delta) {
		reason = .Table_Full
	} else if reserve(&s.tombs, len(s.tombs) + 1) != .None || reserve(&s.changes, len(s.changes) + k) != .None {
		reason = .Out_Of_Memory
	}
	if reason != .None {
		drop(tomb.library, a)
		drop(tomb.notebook, a)
		drop(tomb.topic, a)
		return fail(reason)
	}

	id := n.id
	li, ni := find_library(s, n.library), find_notebook(s, n.library, n.notebook)
	w := 0
	for e in s.edges {
		if e.src == id || e.dst == id {
			push_change(s, nv, Change{kind = .Edge, op = .Delete, note = e.src, peer = e.dst, edge = e.kind})
		} else {
			s.edges[w] = e
			w += 1
		}
	}
	resize(&s.edges, w)
	w = 0
	for b in s.bindings {
		if b.note == id {
			push_change(s, nv, Change{kind = .Binding, op = .Delete, note = id, digest = b.digest})
			drop(b.media, a)
		} else {
			s.bindings[w] = b
			w += 1
		}
	}
	resize(&s.bindings, w)
	note_release(&s.notes[i], a)
	remove_at(&s.notes, i)
	insert_at(&s.tombs, tomb_slot(s, id), tomb)
	push_change(s, nv, Change{kind = .Note, op = .Delete, note = id, revision = rev, library = u32(li + 1), notebook = u32(ni + 1)})
	s.version = nv
	return Result{changed = true, version = nv, id = id, revision = rev}
}

@(private)
do_attach :: proc(s: ^State, g: ^Grant, c: Attach) -> Result {
	a := s.allocator
	if c.id == 0 {return fail(.Invalid_ID)}
	i := find_note(s, c.id)
	if i < 0 {return fail(.Missing)}
	n := &s.notes[i]
	if r := access(g, n, .Attach); r != .None {return fail(r)}
	if r := writable(g, n); r != .None {return fail(r)}
	if c.expected_revision != n.revision {return fail(.Stale_Revision)}
	if !media_valid(c.media_type) {return fail(.Invalid_Media)}
	if c.length > MAX_ATTACHMENT {return fail(.Too_Large)}
	at, found := binding_slot(s, n.id, c.digest)
	if found {
		b := s.bindings[at]
		if b.length != c.length || b.media != c.media_type {return fail(.Object_Conflict)}
		// Exact duplicate: succeeds, changes nothing, advances nothing.
		return Result{version = s.version, id = n.id, revision = n.revision}
	}
	rev, rok := succ(n.revision)
	nv, vok := succ(s.version)
	if !rok || !vok {return fail(.Overflow)}
	if len(s.bindings) + 1 > MAX_BINDINGS || len(s.changes) + 2 > MAX_CHANGES {return fail(.Table_Full)}
	media, mok := dup(c.media_type, a)
	if !mok {return fail(.Out_Of_Memory)}
	b := Binding{n.id, c.digest, c.length, media}
	if !size_ok(s, binding_bytes(&b) + 2 * CHANGE_BYTES) {
		drop(media, a)
		return fail(.Table_Full)
	}
	if reserve(&s.bindings, len(s.bindings) + 1) != .None || reserve(&s.changes, len(s.changes) + 2) != .None {
		drop(media, a)
		return fail(.Out_Of_Memory)
	}
	li, ni := find_library(s, n.library), find_notebook(s, n.library, n.notebook)
	insert_at(&s.bindings, at, b)
	n.revision = rev
	push_change(s, nv, Change{kind = .Note, op = .Put, note = n.id, revision = rev, library = u32(li + 1), notebook = u32(ni + 1)})
	push_change(s, nv, Change{kind = .Binding, op = .Put, note = n.id, revision = rev, digest = c.digest})
	s.version = nv
	return Result{changed = true, version = nv, id = n.id, revision = rev}
}

@(private)
do_link :: proc(s: ^State, g: ^Grant, c: Link) -> Result {
	if c.src == 0 || c.dst == 0 {return fail(.Invalid_ID)}
	if u8(c.kind) > u8(Edge_Kind.Derived_From) {return fail(.Invalid)}
	i := find_note(s, c.src)
	if i < 0 {return fail(.Missing)}
	n := &s.notes[i]
	if r := access(g, n, .Link); r != .None {return fail(r)}
	// The destination must be readable and live; otherwise it does not exist
	// as far as this grant can tell.
	j := find_note(s, c.dst)
	if j < 0 || !note_permits(g, &s.notes[j], .Read) {return fail(.Missing)}
	if r := writable(g, n); r != .None {return fail(r)}
	if c.src == c.dst {return fail(.Self_Link)}
	if c.src_revision != n.revision || c.dst_revision != s.notes[j].revision {return fail(.Stale_Revision)}
	e := Edge{c.src, c.dst, c.kind}
	at, found := edge_slot(s, e)
	if found {return Result{version = s.version, id = n.id, revision = n.revision}}
	rev, rok := succ(n.revision)
	nv, vok := succ(s.version)
	if !rok || !vok {return fail(.Overflow)}
	if len(s.edges) + 1 > MAX_EDGES || len(s.changes) + 2 > MAX_CHANGES {return fail(.Table_Full)}
	if !size_ok(s, EDGE_BYTES + 2 * CHANGE_BYTES) {return fail(.Table_Full)}
	if reserve(&s.edges, len(s.edges) + 1) != .None || reserve(&s.changes, len(s.changes) + 2) != .None {return fail(.Out_Of_Memory)}
	li, ni := find_library(s, n.library), find_notebook(s, n.library, n.notebook)
	insert_at(&s.edges, at, e)
	n.revision = rev
	push_change(s, nv, Change{kind = .Note, op = .Put, note = n.id, revision = rev, library = u32(li + 1), notebook = u32(ni + 1)})
	push_change(s, nv, Change{kind = .Edge, op = .Put, note = c.src, peer = c.dst, edge = c.kind, revision = rev})
	s.version = nv
	return Result{changed = true, version = nv, id = n.id, revision = rev}
}
