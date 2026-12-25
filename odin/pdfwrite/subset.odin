package pdfwrite

// Page subsets (design section 8.1): which objects belong only to removed
// pages, which destinations still lead somewhere, and the catalog entries
// that survive. No object of a removed page is written through any of them.

import "core:mem"
import "core:slice"

@(private)
Pair :: struct {
	key, value: u32, // nodes of one name tree entry
}

// A name and a string of the same bytes are different keys: names are looked
// up in the old /Dests dictionary, strings in the name tree.
@(private)
Named :: struct {
	off, len: int, // the decoded key in `keys`
	text:     bool, // a string; false is a name
	node:     u32,
	seq:      int, // the first of equal keys wins
}

// Built once per source, on its first subset write.
@(private)
Tables :: struct {
	built:  bool,
	// what each page lists: annotations, associated and attached files
	edges:  [dynamic]u32,
	starts: [dynamic]u32, // page i owns edges[starts[i]:starts[i + 1]]
	owned:  []bool, // per object: some page lists it
	named:  [dynamic]Named, // sorted by kind, then key
	keys:   [dynamic]u8,
	dests:  [dynamic]Pair, // the /Dests name tree
	files:  [dynamic]Pair, // the /EmbeddedFiles name tree
}

@(private)
tables_destroy :: proc(t: ^Tables, a: mem.Allocator) {
	delete(t.edges)
	delete(t.starts)
	delete(t.owned, a)
	delete(t.named)
	delete(t.keys)
	delete(t.dests)
	delete(t.files)
	t^ = {}
}

@(private)
add_edge :: proc(s: ^Source, node: u32) -> Failure {
	num, good := ref_target(s, node)
	if !good {
		return nil
	}
	if len(s.tables.edges) >= MAX_NODES {
		return limited("annotations")
	}
	if !push(&s.tables.edges, num) {
		return no_memory()
	}
	s.tables.owned[num] = true
	return nil
}

// Charges one search of `dict` before it runs: every pair it can compare and
// one for the search itself.
@(private)
charge_scan :: proc(s: ^Source, dict: u32, used: ^u64, cap: u64, code: string) -> Failure {
	d := s.pool.nodes[dict]
	pairs := u64(d.count / 2) if d.kind == .Dict else 0
	if !charge(used, pairs + 1, cap) {
		return limited(code)
	}
	return nil
}

@(private)
build_edges :: proc(s: ^Source) -> Failure {
	p := &s.pool
	// Many pages may share one array, so the visits are bounded, not the arrays.
	visits := 0
	for page in s.pages {
		if !push(&s.tables.starts, u32(len(s.tables.edges))) {
			return no_memory()
		}
		dict := s.objs[page.obj].root
		for key in ([2]string{"Annots", "AF"}) {
			list := lookup(s, dict, key) or_return
			arr := p.nodes[list]
			if arr.kind != .Array {
				continue
			}
			for i in 0 ..< int(arr.count) {
				visits += 1
				if visits > MAX_NODES {
					return limited("annotations")
				}
				item := p.kids[int(arr.first) + i]
				add_edge(s, item) or_return
				if key != "Annots" {
					continue
				}
				// One annotation can be listed again and again: every scan of
				// its dictionary is charged.
				annot := resolve(s, item) or_return
				charge_scan(s, annot, &s.budget.probes, MAX_PROBES, "annotations") or_return
				subtype := lookup(s, annot, "Subtype") or_return
				if name_is(p.nodes[subtype].src, "FileAttachment") {
					charge_scan(s, annot, &s.budget.probes, MAX_PROBES, "annotations") or_return
					add_edge(s, dict_find(p, annot, "FS")) or_return
				}
			}
		}
	}
	if !push(&s.tables.starts, u32(len(s.tables.edges))) {
		return no_memory()
	}
	return nil
}

@(private)
Tree_Entry :: struct {
	node:  u32,
	depth: int,
}

// The key and value nodes of a name tree, in order. Each node object is read
// once. `edges` bounds the kid references scheduled over the whole walk: many
// parents may share one array, so the live stack alone does not bound the work.
@(private)
collect_tree :: proc(s: ^Source, root: u32, out: ^[dynamic]Pair, edges := MAX_TREE_NODES) -> Failure {
	p := &s.pool
	visited, err := make([]bool, len(s.objs), s.allocator)
	if err != nil {
		return no_memory()
	}
	defer delete(visited, s.allocator)
	stack: [dynamic]Tree_Entry
	stack, err = make([dynamic]Tree_Entry, 0, 8, s.allocator)
	if err != nil {
		return no_memory()
	}
	defer delete(stack)
	if !push(&stack, Tree_Entry{node = root}) {
		return no_memory()
	}
	nodes := 0
	remaining := edges
	for len(stack) > 0 {
		e := pop(&stack)
		if num, good := ref_target(s, e.node); good {
			if visited[num] {
				continue
			}
			visited[num] = true
		}
		dict := resolve(s, e.node) or_return
		if p.nodes[dict].kind != .Dict || e.depth > MAX_DEPTH {
			continue
		}
		nodes += 1
		if nodes > MAX_TREE_NODES {
			return limited("name-tree")
		}
		names := lookup(s, dict, "Names") or_return
		if arr := p.nodes[names]; arr.kind == .Array {
			for i := 0; i + 1 < int(arr.count); i += 2 {
				if len(out) >= MAX_TREE_NODES {
					return limited("name-tree")
				}
				pair := Pair{key = p.kids[int(arr.first) + i], value = p.kids[int(arr.first) + i + 1]}
				if !push(out, pair) {
					return no_memory()
				}
			}
		}
		kids := lookup(s, dict, "Kids") or_return
		if arr := p.nodes[kids]; arr.kind == .Array {
			// Charged before the first push of this array.
			if int(arr.count) > remaining {
				return limited("name-tree")
			}
			remaining -= int(arr.count)
			for i := int(arr.count) - 1; i >= 0; i -= 1 {
				if !push(&stack, Tree_Entry{node = p.kids[int(arr.first) + i], depth = e.depth + 1}) {
					return no_memory()
				}
			}
		}
	}
	return nil
}

// Appends the decoded bytes of a name or string token.
@(private)
key_bytes :: proc(token: []u8, out: ^[dynamic]u8) -> bool {
	if len(token) == 0 {
		return true
	}
	if token[0] != '/' {
		return decode_string(token, out)
	}
	if err := reserve(out, len(out) + len(token)); err != nil {
		return false
	}
	pos := 1
	for pos < len(token) {
		append(out, name_byte(token, &pos))
	}
	return true
}

@(private)
add_named :: proc(s: ^Source, key, node: u32, text: bool) -> Failure {
	t := &s.tables
	off := len(t.keys)
	if !key_bytes(s.pool.nodes[key].src, &t.keys) {
		return no_memory()
	}
	if len(t.keys) > MAX_DECODED {
		return limited("decoded")
	}
	entry := Named{off = off, len = len(t.keys) - off, text = text, node = node, seq = len(t.named)}
	if !push(&t.named, entry) {
		return no_memory()
	}
	return nil
}

// The order of the index: names before strings, then by decoded bytes.
@(private)
key_order :: proc "contextless" (a_text: bool, a: string, b_text: bool, b: string) -> int {
	if a_text != b_text {
		return 1 if a_text else -1
	}
	if a == b {
		return 0
	}
	return -1 if a < b else 1
}

@(private)
build_names :: proc(s: ^Source) -> Failure {
	p := &s.pool
	t := &s.tables
	old := lookup(s, s.catalog, "Dests") or_return
	if d := p.nodes[old]; d.kind == .Dict {
		for i := 0; i + 1 < int(d.count); i += 2 {
			add_named(s, p.kids[int(d.first) + i], p.kids[int(d.first) + i + 1], false) or_return
		}
	}
	names := lookup(s, s.catalog, "Names") or_return
	dests := dict_find(p, names, "Dests")
	if !is_null(p, dests) {
		collect_tree(s, dests, &t.dests) or_return
	}
	files := dict_find(p, names, "EmbeddedFiles")
	if !is_null(p, files) {
		collect_tree(s, files, &t.files) or_return
	}
	for pair in t.dests {
		key := resolve(s, pair.key) or_return
		if is_string(p, key) {
			add_named(s, key, pair.value, true) or_return
		}
	}
	// Unstable sort with a total order, so it needs no scratch memory.
	keys := t.keys[:]
	context.user_ptr = &keys
	slice.sort_by(t.named[:], proc(a, b: Named) -> bool {
		keys := (^[]u8)(context.user_ptr)^
		if order := key_order(a.text, string(keys[a.off:a.off + a.len]), b.text, string(keys[b.off:b.off + b.len])); order != 0 {
			return order < 0
		}
		return a.seq < b.seq
	})
	return nil
}

@(private)
tables_build :: proc(s: ^Source) -> Failure {
	t := &s.tables
	if t.built {
		return nil
	}
	a := s.allocator
	// What a failed earlier build left behind.
	tables_destroy(t, a)
	err: mem.Allocator_Error
	t.edges, err = make([dynamic]u32, 0, 8, a)
	if err != nil {
		return no_memory()
	}
	t.starts, err = make([dynamic]u32, 0, len(s.pages) + 1, a)
	if err != nil {
		return no_memory()
	}
	t.owned, err = make([]bool, len(s.objs), a)
	if err != nil {
		return no_memory()
	}
	t.named, err = make([dynamic]Named, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	t.keys, err = make([dynamic]u8, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	t.dests, err = make([dynamic]Pair, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	t.files, err = make([dynamic]Pair, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	build_edges(s) or_return
	build_names(s) or_return
	t.built = true
	return nil
}

// Whether the object belongs only to pages that are not part of this output.
@(private)
subset_drops :: proc(j: ^Job, src, obj: u32) -> (dropped: bool, f: Failure) {
	s := &j.e.sources[src]
	p := &s.pool
	if s.tables.owned[obj] {
		return j.e.live[src][obj] != j.e.serial, nil
	}
	// A widget or field that no page lists, placed on a removed page.
	load(s, obj, 0) or_return
	dict := s.objs[obj].root
	if p.nodes[dict].kind != .Dict {
		return false, nil
	}
	subtype := lookup(s, dict, "Subtype") or_return
	if !name_is(p.nodes[subtype].src, "Widget") && is_null(p, dict_find(p, dict, "FT")) {
		return false, nil
	}
	page, good := ref_target(s, dict_find(p, dict, "P"))
	return good && s.objs[page].role == .Page && !picked(j, src, page), nil
}

@(private)
Field_Entry :: struct {
	obj:      u32,
	depth:    int,
	expanded: bool,
}

// A field whose kids are all dropped is dropped too.
@(private)
form_walk :: proc(j: ^Job, src: u32) -> Failure {
	s := &j.e.sources[src]
	p := &s.pool
	form := lookup(s, s.catalog, "AcroForm") or_return
	fields := lookup(s, form, "Fields") or_return
	arr := p.nodes[fields]
	if arr.kind != .Array {
		return nil
	}
	stack, err := make([dynamic]Field_Entry, 0, 8, s.allocator)
	if err != nil {
		return no_memory()
	}
	defer delete(stack)
	// Many parents may share one kid array, so visits are counted, over every
	// part, before the references are looked at.
	if int(arr.count) > MAX_TREE_NODES || !charge(&s.budget.form, u64(arr.count), MAX_FORM_VISITS) {
		return limited("form")
	}
	for i := int(arr.count) - 1; i >= 0; i -= 1 {
		if num, good := ref_target(s, p.kids[int(arr.first) + i]); good {
			if !push(&stack, Field_Entry{obj = num}) {
				return no_memory()
			}
		}
	}
	for len(stack) > 0 {
		e := pop(&stack)
		if !e.expanded {
			if j.e.seen[src][e.obj] == j.e.serial {
				continue
			}
			j.e.seen[src][e.obj] = j.e.serial
			if j.e.mark[src][e.obj] == j.e.serial || s.objs[e.obj].role != .Plain {
				continue
			}
			dropped := subset_drops(j, src, e.obj) or_return
			if dropped {
				drop(j, src, e.obj)
				continue
			}
		}
		load(s, e.obj, 0) or_return
		kids := lookup(s, s.objs[e.obj].root, "Kids") or_return
		list := p.nodes[kids]
		if list.kind != .Array || list.count == 0 {
			continue
		}
		if !e.expanded {
			if e.depth >= MAX_DEPTH {
				return damaged("form-depth")
			}
			if !push(&stack, Field_Entry{obj = e.obj, depth = e.depth, expanded = true}) {
				return no_memory()
			}
			if !charge(&s.budget.form, u64(list.count), MAX_FORM_VISITS) {
				return limited("form")
			}
			for i := int(list.count) - 1; i >= 0; i -= 1 {
				if num, good := ref_target(s, p.kids[int(list.first) + i]); good {
					if len(stack) >= MAX_TREE_NODES {
						return limited("form")
					}
					if !push(&stack, Field_Entry{obj = num, depth = e.depth + 1}) {
						return no_memory()
					}
				}
			}
			continue
		}
		if !charge(&s.budget.form, u64(list.count), MAX_FORM_VISITS) {
			return limited("form")
		}
		all := true
		for i in 0 ..< int(list.count) {
			num, good := ref_target(s, p.kids[int(list.first) + i])
			if !good || j.e.mark[src][num] != j.e.serial || j.e.number[src][num] != 0 {
				all = false
				break
			}
		}
		if all {
			drop(j, src, e.obj)
		}
	}
	return nil
}

@(private)
Target :: enum u8 {
	Unknown,
	Kept,
	Removed,
}

@(private)
find_named :: proc(t: ^Tables, key: []u8, text: bool) -> (u32, bool) {
	low, high := 0, len(t.named)
	want := string(key)
	for low < high {
		mid := int(uint(low + high) >> 1)
		n := t.named[mid]
		if key_order(n.text, string(t.keys[n.off:n.off + n.len]), text, want) < 0 {
			low = mid + 1
		} else {
			high = mid
		}
	}
	if low == len(t.named) {
		return 0, false
	}
	n := t.named[low]
	return n.node, key_order(n.text, string(t.keys[n.off:n.off + n.len]), text, want) == 0
}

// The destination a name or string at `v` stands for. `owner` is the object
// that holds it, when one does: the answer is kept there, so its key is decoded
// once, however often and through however many references it is named.
@(private)
named_target :: proc(j: ^Job, src, v, owner: u32, owned: bool) -> (next: u32, found: bool, f: Failure) {
	s := &j.e.sources[src]
	t := &s.tables
	if len(t.named) == 0 {
		return 0, false, nil
	}
	if owned {
		switch s.objs[owner].named {
		case .Unsought:
		case .Miss:
			return 0, false, nil
		case .Found:
			return s.objs[owner].named_next, true, nil
		}
	}
	token := s.pool.nodes[v].src
	if !charge(&s.budget.key_bytes, u64(len(token)), MAX_DECODED) {
		return 0, false, limited("destinations")
	}
	clear(&j.e.key)
	if !key_bytes(token, &j.e.key) {
		return 0, false, no_memory()
	}
	next, found = find_named(t, j.e.key[:], is_string(&s.pool, v))
	if owned {
		s.objs[owner].named = .Found if found else .Miss
		s.objs[owner].named_next = next
	}
	return next, found, nil
}

// Where a destination or GoTo action leads. A cycle counts as removed.
@(private)
destination :: proc(j: ^Job, src, node: u32) -> (target: Target, f: Failure) {
	s := &j.e.sources[src]
	p := &s.pool
	cur := node
	for _ in 0 ..< 32 {
		if !charge(&s.budget.hops, 1, MAX_HOPS) {
			return .Unknown, limited("destinations")
		}
		v, owner, owned := resolve_owned(s, cur) or_return
		n := p.nodes[v]
		switch {
		case n.kind == .Array:
			if n.count == 0 {
				return .Unknown, nil
			}
			page, good := ref_target(s, p.kids[n.first])
			if !good || s.objs[page].role != .Page {
				return .Unknown, nil
			}
			return .Kept if picked(j, src, page) else .Removed, nil
		case n.kind == .Dict:
			charge_scan(s, v, &s.budget.dest_probes, MAX_DEST_PROBES, "destinations") or_return
			cur = dict_find(p, v, "D")
			if is_null(p, cur) {
				return .Unknown, nil
			}
		case is_name(p, v) || is_string(p, v):
			next, found := named_target(j, src, v, owner, owned) or_return
			if !found {
				return .Unknown, nil
			}
			cur = next
		case:
			return .Unknown, nil
		}
	}
	return .Removed, nil
}

// Whether `value` is a GoTo action to a removed page.
@(private)
goto_removed :: proc(j: ^Job, src, value: u32) -> (removed: bool, f: Failure) {
	s := &j.e.sources[src]
	p := &s.pool
	action := resolve(s, value) or_return
	if p.nodes[action].kind != .Dict {
		return false, nil
	}
	// Many links can share one action, so each search is charged, not each action.
	charge_scan(s, action, &s.budget.dest_probes, MAX_DEST_PROBES, "destinations") or_return
	kind := lookup(s, action, "S") or_return
	if !name_is(p.nodes[kind].src, "GoTo") {
		return false, nil
	}
	charge_scan(s, action, &s.budget.dest_probes, MAX_DEST_PROBES, "destinations") or_return
	d := dict_find(p, action, "D")
	if is_null(p, d) {
		return false, nil
	}
	target := destination(j, src, d) or_return
	return target == .Removed, nil
}

@(private)
open_action_removed :: proc(j: ^Job, src, value: u32) -> (removed: bool, f: Failure) {
	s := &j.e.sources[src]
	v := resolve(s, value) or_return
	if s.pool.nodes[v].kind == .Array {
		target := destination(j, src, v) or_return
		return target == .Removed, nil
	}
	removed = goto_removed(j, src, v) or_return
	return removed, nil
}

// " /Name << /Names [ ... ] >>" with the pairs that survive.
@(private)
emit_name_tree :: proc(j: ^Job, c: Ctx, name: string, pairs: []Pair, files: bool) -> Failure {
	puts(&j.out, " /")
	puts(&j.out, name)
	puts(&j.out, " << /Names [")
	for pair in pairs {
		if files {
			// The file specification of a removed page only goes with it.
			if j.e.sources[c.src].pool.nodes[pair.value].kind == .Ref {
				_, res := reference(j, c.src, pair.value, false) or_return
				if res == .Dropped {
					continue
				}
			}
		} else {
			target := destination(j, c.src, pair.value) or_return
			if target == .Removed {
				continue
			}
		}
		puts(&j.out, " ")
		emit_value(j, c, pair.key) or_return
		puts(&j.out, " ")
		emit_value(j, c, pair.value) or_return
	}
	puts(&j.out, " ] >>")
	return nil
}

@(private)
names_subset :: proc(j: ^Job, c: Ctx, value: u32) -> Failure {
	s := &j.e.sources[c.src]
	p := &s.pool
	names := resolve(s, value) or_return
	d := p.nodes[names]
	if d.kind != .Dict {
		return nil
	}
	puts(&j.out, " /Names <<")
	for i := 0; i + 1 < int(d.count); i += 2 {
		key := p.kids[int(d.first) + i]
		k := p.nodes[key].src
		if shadowed(p, d, i) {
			continue
		}
		switch {
		case name_is(k, "Dests"):
			emit_name_tree(j, c, "Dests", s.tables.dests[:], false) or_return
		case name_is(k, "EmbeddedFiles"):
			emit_name_tree(j, c, "EmbeddedFiles", s.tables.files[:], true) or_return
		case name_is(k, "JavaScript") || name_is(k, "AP"):
			emit_pair(j, c, key, p.kids[int(d.first) + i + 1]) or_return
		case:
			// Templates and Pages hold hidden pages.
			j.warnings += {.Document_Data}
		}
	}
	puts(&j.out, " >>")
	return nil
}

// The old /Dests dictionary without the names of removed pages.
@(private)
dests_subset :: proc(j: ^Job, c: Ctx, value: u32) -> Failure {
	s := &j.e.sources[c.src]
	p := &s.pool
	dests := resolve(s, value) or_return
	d := p.nodes[dests]
	if d.kind != .Dict {
		return nil
	}
	puts(&j.out, " /Dests <<")
	for i := 0; i + 1 < int(d.count); i += 2 {
		if shadowed(p, d, i) {
			continue
		}
		target := destination(j, c.src, p.kids[int(d.first) + i + 1]) or_return
		if target != .Removed {
			emit_pair(j, c, p.kids[int(d.first) + i], p.kids[int(d.first) + i + 1]) or_return
		}
	}
	puts(&j.out, " >>")
	return nil
}

@(private, rodata)
SUBSET_COPIED := [10]string {
	"Extensions", "Lang", "PageLayout", "PageMode", "ViewerPreferences",
	"OutputIntents", "OCProperties", "Metadata", "URI", "AA",
}

@(private)
catalog_subset :: proc(j: ^Job, c: Ctx) -> Failure {
	s := &j.e.sources[c.src]
	p := &s.pool
	d := p.nodes[s.catalog]
	entry: for i := 0; i + 1 < int(d.count); i += 2 {
		key := p.kids[int(d.first) + i]
		value := p.kids[int(d.first) + i + 1]
		k := p.nodes[key].src
		if shadowed(p, d, i) || name_is(k, "Type") || name_is(k, "Pages") || name_is(k, "Version") ||
		   name_is(k, "NeedsRendering") {
			continue
		}
		for name in SUBSET_COPIED {
			if name_is(k, name) {
				emit_pair(j, c, key, value) or_return
				continue entry
			}
		}
		switch {
		case name_is(k, "StructTreeRoot") || name_is(k, "MarkInfo"):
			j.warnings += {.Structure}
		case name_is(k, "PageLabels"):
			j.warnings += {.Page_Labels}
		case name_is(k, "OpenAction"):
			removed := open_action_removed(j, c.src, value) or_return
			if !removed {
				emit_pair(j, c, key, value) or_return
			}
		case name_is(k, "Names"):
			names_subset(j, c, value) or_return
		case name_is(k, "Dests"):
			dests_subset(j, c, value) or_return
		case name_is(k, "AcroForm"):
			form := resolve(s, value) or_return
			if p.nodes[form].kind == .Dict {
				puts(&j.out, " /AcroForm <<")
				emit_entries(j, c, form, "XFA") or_return
				puts(&j.out, " >>")
			}
		case name_is(k, "Outlines"):
			if len(j.e.outline) > 0 {
				puts(&j.out, " /Outlines ")
				put_ref(&j.out, j.e.outline[0].number)
			}
		case:
			j.warnings += {.Document_Data}
		}
	}
	return nil
}

// Marks what the picked pages list, prunes the form and the outline.
@(private)
subset_prepare :: proc(j: ^Job, src: u32) -> Failure {
	s := &j.e.sources[src]
	tables_build(s) or_return
	t := &s.tables
	for pick in j.plan.picks {
		for k in t.starts[pick.page] ..< t.starts[pick.page + 1] {
			j.e.live[src][t.edges[k]] = j.e.serial
		}
	}
	form_walk(j, src) or_return
	return outline_prepare(j, src)
}
