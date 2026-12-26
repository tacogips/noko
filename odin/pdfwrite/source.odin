package pdfwrite

// One input document. Objects are parsed on demand and cached. A Source
// borrows its input bytes and must not be copied or moved after source_open:
// the emitter points into it.

import "core:mem"

@(private)
Obj_State :: enum u8 {
	Unread,
	Reading,
	Ready,
}

@(private)
Role :: enum u8 {
	Plain,
	Page,
	Tree,
}

// What a destination key held by an object led to. Only where the name points
// is kept, never whether a part's pages include it.
@(private)
Named_State :: enum u8 {
	Unsought,
	Miss,
	Found,
}

@(private)
Obj :: struct {
	kind:    Obj_Kind,
	state:   Obj_State,
	role:    Role,
	seen:    bool, // an xref section named it
	stream:  bool,
	located: bool, // a member found in its object stream header
	gen:     u16,
	index:   u32, // Member: position in the object stream
	page:    u32, // Page: zero-based index
	decoded: u32, // an object stream: its index in `streams` plus one
	root:    u32, // node of the value
	at:      u64,
	pay_off: int, // stream: payload start; member: value start in the decoded stream
	pay_len: int, // stream: payload length; member: length of its span
	named:      Named_State,
	named_next: u32, // Found: node of the named destination
}

// The inheritable page attributes in the order of `Page.inherit`.
@(private, rodata)
INHERITED := [4]string{"MediaBox", "CropBox", "Resources", "Rotate"}

@(private)
Page :: struct {
	obj:     u32,
	inherit: [4]u32, // node of each effective value, NULL_NODE when absent
}

Source :: struct {
	data:      []u8, // lifetime: borrowed from the caller until source_close
	allocator: mem.Allocator,
	budget:    ^Budget, // lifetime: the command's budget outlives its sources
	pool:      Pool,
	objs:      [dynamic]Obj,
	streams:   [dynamic][]u8, // decoded object streams, owned
	pages:     [dynamic]Page,
	id:        [dynamic]u8, // decoded first element of the trailer /ID
	cipher:    Cipher_State,
	major:     int,
	minor:     int,
	info:      u32, // trailer /Info node
	catalog:   u32, // catalog dictionary node
	catalog_obj:   u32, // the object holding it, 0 when it is direct
	catalog_plain: bool, // its strings are not encrypted on their own
	tables:    Tables, // built on the first subset write
	in_use:    int,
}

source_close :: proc(s: ^Source) {
	if s == nil || s.allocator.procedure == nil {
		return
	}
	a := s.allocator
	tables_destroy(&s.tables, a)
	pool_destroy(&s.pool)
	delete(s.objs)
	for b in s.streams {
		delete(b, a)
	}
	delete(s.streams)
	delete(s.pages)
	delete(s.id)
	cipher_wipe(&s.cipher)
	s^ = {}
}

source_pages :: proc(s: ^Source) -> int {
	return len(s.pages)
}

source_objects :: proc(s: ^Source) -> int {
	return s.in_use
}

source_encrypted :: proc(s: ^Source) -> bool {
	return s.cipher.active
}

// Loads and parses one object. Reaching it again while it is being read is a
// loop. A free or missing number stays null.
@(private)
load :: proc(s: ^Source, num: u32, depth: int) -> Failure {
	if int(num) >= len(s.objs) {
		return nil
	}
	o := s.objs[num]
	switch o.kind {
	case .Free, .Virtual:
		return nil
	case .Offset, .Member:
	}
	switch o.state {
	case .Ready:
		return nil
	case .Reading:
		return damaged("object-loop")
	case .Unread:
	}
	if depth > 4 {
		return damaged("object-loop")
	}
	s.objs[num].state = .Reading
	if o.kind == .Offset {
		load_offset(s, num, depth) or_return
	} else {
		load_member(s, num, depth) or_return
	}
	s.objs[num].state = .Ready
	return nil
}

@(private)
load_offset :: proc(s: ^Source, num: u32, depth: int) -> Failure {
	o := s.objs[num]
	if o.at >= u64(len(s.data)) {
		return damaged("object-offset")
	}
	pos := int(o.at)
	found_num, gen, good := object_header(s.data, &pos)
	if !good || found_num != u64(num) || gen != u64(o.gen) {
		return damaged("object-header")
	}
	root := parse_value(&s.pool, s.data, &pos, 0) or_return
	s.objs[num].root = root
	if s.pool.nodes[root].kind != .Dict {
		return nil
	}
	found, start_ok := stream_start(s.data, &pos)
	if !found {
		return nil
	}
	if !start_ok {
		return damaged("stream-keyword")
	}
	length_node := dict_find(&s.pool, root, "Length")
	ln := s.pool.nodes[length_node]
	if ln.kind == .Ref {
		target := ln.first
		if int(target) >= len(s.objs) || s.objs[target].kind == .Free || u32(s.objs[target].gen) != ln.count {
			return damaged("stream-length")
		}
		if s.objs[target].state == .Reading {
			return damaged("object-loop")
		}
		if depth >= 1 {
			return damaged("stream-length")
		}
		load(s, target, depth + 1) or_return
		if s.objs[target].stream {
			return damaged("stream-length")
		}
		length_node = s.objs[target].root
	}
	length, have := node_int(&s.pool, length_node)
	if !have || !stream_end(s.data, pos, length) {
		return damaged("stream-length")
	}
	s.objs[num].stream = true
	s.objs[num].pay_off = pos
	s.objs[num].pay_len = int(length)
	return nil
}

// Decodes an object stream once and records the span of each of its members:
// from its offset to the next one, whether or not that neighbour is still in
// use. Offsets must increase.
@(private)
open_object_stream :: proc(s: ^Source, stm: u32, depth: int) -> Failure {
	if int(stm) >= len(s.objs) || s.objs[stm].kind != .Offset {
		return damaged("object-stream")
	}
	if s.objs[stm].decoded != 0 {
		return nil
	}
	load(s, stm, depth + 1) or_return
	o := s.objs[stm]
	if !o.stream {
		return damaged("object-stream")
	}
	dict := o.root
	raw := s.data[o.pay_off:o.pay_off + o.pay_len]
	plain: []u8
	owned := false
	defer if owned {
		delete(plain, s.allocator)
	}
	if s.cipher.active {
		buf, err := make([dynamic]u8, 0, len(raw), s.allocator)
		if err != nil {
			return no_memory()
		}
		f := decrypt_payload(s, stm, dict, raw, &buf)
		if f != nil {
			delete(buf)
			return f
		}
		decoded, df := decode_structure(s, dict, buf[:])
		delete(buf)
		if df != nil {
			return df
		}
		plain, owned = decoded, true
	} else {
		decoded, df := decode_structure(s, dict, raw)
		if df != nil {
			return df
		}
		plain, owned = decoded, true
	}
	count, ok1 := node_int(&s.pool, dict_find(&s.pool, dict, "N"))
	first, ok2 := node_int(&s.pool, dict_find(&s.pool, dict, "First"))
	if !ok1 || !ok2 || count < 0 || first < 0 || first > i64(len(plain)) {
		return damaged("object-stream")
	}
	if count > MAX_SLOTS || !charge(&s.budget.entries, u64(count), MAX_XREF_ENTRIES) {
		return limited("xref-entries")
	}
	header := plain[:first]
	pos := 0
	body := len(plain) - int(first)
	previous := -1
	open := -1 // the live member whose span the next offset ends
	for i in 0 ..< int(count) {
		skip_space(header, &pos)
		num, good_num := read_uint(header, &pos)
		skip_space(header, &pos)
		off, good_off := read_uint(header, &pos)
		if !good_num || !good_off || off >= u64(body) || int(off) <= previous {
			return damaged("object-stream")
		}
		previous = int(off)
		if open >= 0 {
			s.objs[open].pay_len = int(first) + int(off) - s.objs[open].pay_off
			open = -1
		}
		if num < u64(len(s.objs)) {
			m := &s.objs[num]
			if m.kind == .Member && m.at == u64(stm) && m.index == u32(i) {
				m.pay_off = int(first) + int(off)
				m.located = true
				open = int(num)
			}
		}
	}
	if open >= 0 {
		s.objs[open].pay_len = len(plain) - s.objs[open].pay_off
	}
	if !push(&s.streams, plain) {
		return no_memory()
	}
	owned = false
	s.objs[stm].decoded = u32(len(s.streams))
	return nil
}

@(private)
load_member :: proc(s: ^Source, num: u32, depth: int) -> Failure {
	stm := s.objs[num].at
	if stm >= u64(len(s.objs)) {
		return damaged("object-stream")
	}
	open_object_stream(s, u32(stm), depth) or_return
	o := s.objs[num]
	if !o.located {
		return damaged("object-stream")
	}
	// Nothing of the next member can be read.
	span := s.streams[s.objs[stm].decoded - 1][o.pay_off:o.pay_off + o.pay_len]
	pos := 0
	root := parse_value(&s.pool, span, &pos, 0) or_return
	skip_space(span, &pos)
	if pos != len(span) {
		return damaged("object-stream")
	}
	s.objs[num].root = root
	return nil
}

// The object a Ref node names, if it names one in use.
@(private)
ref_target :: proc "contextless" (s: ^Source, n: u32) -> (num: u32, ok: bool) {
	node := s.pool.nodes[n]
	if node.kind != .Ref || int(node.first) >= len(s.objs) {
		return 0, false
	}
	o := s.objs[node.first]
	if node.count == VIRTUAL_GEN {
		return node.first, o.kind == .Virtual
	}
	#partial switch o.kind {
	case .Offset, .Member:
		return node.first, u32(o.gen) == node.count
	}
	return 0, false
}

// The value behind a node: references are followed, at most 32 deep. owner is
// the object the last one names, the one that holds v; owned is false for a
// direct node or an invalid reference.
@(private)
resolve_owned :: proc(s: ^Source, n: u32) -> (v: u32, owner: u32, owned: bool, f: Failure) {
	cur := n
	for _ in 0 ..< 32 {
		if s.pool.nodes[cur].kind != .Ref {
			return cur, owner, owned, nil
		}
		num, good := ref_target(s, cur)
		if !good {
			return NULL_NODE, 0, false, nil
		}
		load(s, num, 0) or_return
		owner, owned = num, true
		cur = s.objs[num].root
	}
	return NULL_NODE, 0, false, nil
}

@(private)
resolve :: proc(s: ^Source, n: u32) -> (v: u32, f: Failure) {
	v, _, _ = resolve_owned(s, n) or_return
	return
}

// The resolved value of a dictionary entry.
@(private)
lookup :: proc(s: ^Source, dict: u32, key: string) -> (u32, Failure) {
	return resolve(s, dict_find(&s.pool, dict, key))
}

@(private)
read_header :: proc(s: ^Source, bytes: []u8) -> Failure {
	limit := min(len(bytes), 1024)
	for i in 0 ..< limit {
		if i + 8 <= len(bytes) && string(bytes[i:i + 5]) == "%PDF-" {
			h := bytes[i:]
			if !is_digit(h[5]) || h[6] != '.' || !is_digit(h[7]) {
				return damaged("header")
			}
			s.data = h
			s.major = int(h[5] - '0')
			s.minor = int(h[7] - '0')
			return nil
		}
	}
	return damaged("header")
}

@(private)
startxref_offset :: proc "contextless" (data: []u8) -> (u64, bool) {
	low := max(0, len(data) - 2048)
	for i := len(data) - 9; i >= low; i -= 1 {
		if string(data[i:i + 9]) == "startxref" {
			pos := i + 9
			skip_space(data, &pos)
			return read_uint(data, &pos)
		}
	}
	return 0, false
}

// Registers a direct inherited dictionary as one object, so that many pages
// share it instead of each holding a copy.
@(private)
add_virtual :: proc(s: ^Source, root, owner: u32) -> (u32, Failure) {
	num := len(s.objs)
	if !charge(&s.budget.slots, 1, MAX_SLOTS) {
		return 0, limited("objects")
	}
	if !push(&s.objs, Obj{kind = .Virtual, state = .Ready, root = root, at = u64(owner)}) {
		return 0, no_memory()
	}
	return add_node(&s.pool, Node{kind = .Ref, first = u32(num), count = VIRTUAL_GEN})
}

@(private)
Walk_Entry :: struct {
	ref:     u32, // Ref node of this tree node
	depth:   int,
	inherit: [4]u32,
}

// An iterative preorder walk of the page tree.
@(private)
walk_pages :: proc(s: ^Source, root: u32) -> Failure {
	p := &s.pool
	stack, err := make([dynamic]Walk_Entry, 0, 16, s.allocator)
	if err != nil {
		return no_memory()
	}
	defer delete(stack)
	if !push(&stack, Walk_Entry{ref = root}) {
		return no_memory()
	}
	nodes := 0
	for len(stack) > 0 {
		e := pop(&stack)
		if e.depth > MAX_DEPTH {
			return damaged("page-tree")
		}
		num, good := ref_target(s, e.ref)
		if !good {
			return damaged("page-tree")
		}
		load(s, num, 0) or_return
		if s.objs[num].role != .Plain || s.objs[num].kind == .Virtual {
			return damaged("page-tree")
		}
		dict := s.objs[num].root
		if p.nodes[dict].kind != .Dict {
			return damaged("page-tree")
		}
		nodes += 1
		if nodes > MAX_TREE_NODES {
			return limited("page-tree")
		}
		type := lookup(s, dict, "Type") or_return
		kids := dict_find(p, dict, "Kids")
		leaf := is_null(p, kids)
		if !is_null(p, type) {
			switch {
			case name_is(p.nodes[type].src, "Page"):
				leaf = true
			case name_is(p.nodes[type].src, "Pages"):
				leaf = false
			case:
				return damaged("page-tree")
			}
		}
		inherit := e.inherit
		for key, i in INHERITED {
			v := dict_find(p, dict, key)
			if is_null(p, v) {
				continue
			}
			inherit[i] = v
			if i == 2 && !leaf && p.nodes[v].kind == .Dict {
				virtual, vf := add_virtual(s, v, num)
				if vf != nil {
					return vf
				}
				inherit[i] = virtual
			}
		}
		if leaf {
			if len(s.pages) >= MAX_PAGES {
				return limited("pages")
			}
			s.objs[num].role = .Page
			s.objs[num].page = u32(len(s.pages))
			if !push(&s.pages, Page{obj = num, inherit = inherit}) {
				return no_memory()
			}
			continue
		}
		s.objs[num].role = .Tree
		count := lookup(s, dict, "Count") or_return
		if !is_null(p, count) {
			v, have := node_int(p, count)
			if !have || v < 0 {
				return damaged("page-tree")
			}
			if v > MAX_PAGES {
				return limited("pages")
			}
		}
		list := lookup(s, dict, "Kids") or_return
		arr := p.nodes[list]
		if arr.kind != .Array {
			return damaged("page-tree")
		}
		for i := int(arr.count) - 1; i >= 0; i -= 1 {
			kid := p.kids[int(arr.first) + i]
			if p.nodes[kid].kind != .Ref {
				return damaged("page-tree")
			}
			if len(stack) >= MAX_TREE_NODES {
				return limited("page-tree")
			}
			if !push(&stack, Walk_Entry{ref = kid, depth = e.depth + 1, inherit = inherit}) {
				return no_memory()
			}
		}
	}
	if len(s.pages) == 0 {
		return damaged("page-tree")
	}
	return nil
}

@(private)
open_steps :: proc(s: ^Source, bytes: []u8, use_password: bool, password: []u8) -> Failure {
	a := s.allocator
	read_header(s, bytes) or_return
	pool_init(&s.pool, s.budget, a) or_return
	err: mem.Allocator_Error
	s.objs, err = make([dynamic]Obj, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	s.streams, err = make([dynamic][]u8, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	s.pages, err = make([dynamic]Page, 0, 8, a)
	if err != nil {
		return no_memory()
	}
	s.id, err = make([dynamic]u8, 0, 16, a)
	if err != nil {
		return no_memory()
	}
	start, have := startxref_offset(s.data)
	if !have {
		return damaged("startxref")
	}
	trailer := read_xref(s, start) or_return
	for o in s.objs {
		if o.kind == .Offset || o.kind == .Member {
			s.in_use += 1
		}
	}
	p := &s.pool
	s.info = dict_find(p, trailer, "Info")

	id := resolve(s, dict_find(p, trailer, "ID")) or_return
	if p.nodes[id].kind == .Array && p.nodes[id].count > 0 {
		first := resolve(s, p.kids[p.nodes[id].first]) or_return
		if is_string(p, first) && !decode_string(p.nodes[first].src, &s.id) {
			return no_memory()
		}
	}

	encrypt := dict_find(p, trailer, "Encrypt")
	if !is_null(p, encrypt) {
		if !use_password {
			return Fault{status = .Password_Required, code = "encrypted"}
		}
		authenticate(s, encrypt, password) or_return
	}

	catalog := lookup(s, trailer, "Root") or_return
	if p.nodes[catalog].kind != .Dict {
		return damaged("catalog")
	}
	s.catalog = catalog
	s.catalog_plain = true
	if num, good := ref_target(s, dict_find(p, trailer, "Root")); good {
		s.catalog_obj = num
		s.catalog_plain = s.objs[num].kind == .Member
	}
	version := lookup(s, catalog, "Version") or_return
	if name_is(p.nodes[version].src, "2.0") {
		s.major = max(s.major, 2)
	}
	pages := dict_find(p, catalog, "Pages")
	if p.nodes[pages].kind != .Ref {
		return damaged("page-tree")
	}
	return walk_pages(s, pages)
}

// Reads the structure of one document. `bytes` is borrowed until
// source_close. The password is used only when the file is encrypted;
// use_password = false makes an encrypted file fail with Password_Required.
// source_close must be called whatever the result is.
source_open :: proc(
	s: ^Source,
	bytes: []u8,
	use_password: bool,
	password: []u8,
	b: ^Budget,
	a: mem.Allocator,
) -> Failure {
	s^ = Source{allocator = a, budget = b}
	return open_steps(s, bytes, use_password, password)
}
