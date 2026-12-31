package servicemanifest

// Load a source set from one private root through the `Fs` seam.
//
//   index.json       editable graph, strict and versioned
//   host-pins.json   trusted host map, outside the editable graph
//   <dir>/noko-plugin.toml and the entrypoint files it names
//
// Origins are checked against the host map before any referenced file is read.

import catalog "../connectors/catalog"
import "core:mem"
import "core:strings"

@(private)
CONTENT_VERSION :: 1
@(private)
FRAME_BASE :: 24 // version, manifest length, entrypoint count
@(private)
FRAME_ENTRY :: 16 // path length, byte length

Loaded :: struct {
	package_root: string,
	local_root:   string,
	sources:      []Source,
	pins:         []Pin, // package sources only, from the host map
	meta:         [][]Manifest_Op, // parallel to sources
	dirs:         []string, // parallel to sources
	store:        Store,
}

Service :: struct {
	loaded:  Loaded,
	catalog: Catalog,
}

Preflight :: enum u8 {
	Eligible,
	Denied,
	Stale,
	External,
	Unavailable,
	Internal,
}

@(private)
Pin_Entry :: struct {
	key, dir, id, version: string,
	kind:                  Source_Kind,
	digest:                Digest,
	has_digest:            bool,
}

@(private)
Contract :: struct {
	kind:          Op_Kind,
	name:          string,
	input, output: string,
	used:          bool,
}

@(private)
Index_Source :: struct {
	key, dir, id, version: string,
	kind:                  Source_Kind,
	children:              [MAX_LIST]string,
	n_children:            int,
	first, n_contracts:    int, // range in the shared contract table
}

@(private)
Index :: struct {
	package_root, local_root: string,
	sources:                  [MAX_SOURCES]Index_Source,
	n_sources:                int,
	contracts:                [MAX_OPERATIONS]Contract,
	n_contracts:              int,
}

@(private)
read_error :: proc "contextless" (s: Read_Status) -> Source_Error {
	switch s {
	case .Ok: return .None
	case .Missing: return .Missing_File
	case .Unsafe: return .Unsafe_Path
	case .Too_Large: return .Budget
	case .Changed: return .Changed
	case .Unreadable: return .Unreadable
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	return .Unreadable
}

@(private)
read_rel :: proc(fs: Fs, rel: string, limit: int, a: mem.Allocator) -> ([]byte, Source_Error) {
	if fs.read == nil {return nil, .Unreadable}
	b, st := fs.read(fs.data, rel, limit, a)
	if st != .Ok {
		delete(b, a)
		return nil, read_error(st)
	}
	if len(b) > limit {
		delete(b, a)
		return nil, .Budget
	}
	return b, .None
}

@(private)
parse_kind :: proc "contextless" (s: string) -> (Source_Kind, bool) {
	switch s {
	case "package": return .Package, true
	case "local": return .Local, true
	}
	return .Package, false
}

@(private)
hex_digest :: proc "contextless" (s: string) -> (d: Digest, ok: bool) {
	if len(s) != 64 {return {}, false}
	for i in 0 ..< 32 {
		hi, ok1 := hex_val(s[2 * i])
		lo, ok2 := hex_val(s[2 * i + 1])
		if !ok1 || !ok2 {return {}, false}
		d[i] = hi << 4 | lo
	}
	return d, true
}

@(private)
hex_val :: proc "contextless" (c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	}
	return 0, false
}

@(private)
header_ok :: proc(t: ^Jtree, root: int, allowed: []string, version: u64) -> bool {
	if t.nodes[root].kind != .Object || !jonly(t, root, allowed) {return false}
	v := jget(t, root, "version")
	return v >= 0 && t.nodes[v].kind == .Number && t.nodes[v].num == version
}

// -- host pin map ----------------------------------------------------------

@(private)
parse_pins :: proc(src: []byte, out: ^[MAX_SOURCES]Pin_Entry, a: mem.Allocator) -> (n: int, err: Source_Error) {
	t, root := json_parse(src, a) or_return
	defer jtree_destroy(&t)
	keys := [?]string{"version", "sources"}
	if !header_ok(&t, root, keys[:], PINS_VERSION) {return 0, .Bad_Value}
	list := jget(&t, root, "sources")
	if list < 0 || t.nodes[list].kind != .Array {return 0, .Bad_Value}
	if t.nodes[list].count > MAX_SOURCES {return 0, .Budget}
	allowed := [?]string{"key", "kind", "dir", "id", "version", "digest"}
	for m := t.nodes[list].first; m >= 0; m = t.nodes[m].next {
		if t.nodes[m].kind != .Object || !jonly(&t, m, allowed[:]) {return 0, .Bad_Value}
		e: Pin_Entry
		e.key = jstr_req(&t, m, "key") or_return
		kind_name := jstr_req(&t, m, "kind") or_return
		e.dir = jstr_req(&t, m, "dir") or_return
		ok: bool
		if e.kind, ok = parse_kind(kind_name); !ok {return 0, .Unknown_Item}
		if !safe_rel(e.dir) {return 0, .Unsafe_Path}
		if !valid_name(e.key) {return 0, .Bad_Value}
		has_id, has_ver, has_dig := jget(&t, m, "id") >= 0, jget(&t, m, "version") >= 0, jget(&t, m, "digest") >= 0
		if e.kind == .Package {
			if !(has_id && has_ver && has_dig) {return 0, .Bad_Value}
			e.id = jstr_req(&t, m, "id") or_return
			e.version = jstr_req(&t, m, "version") or_return
			hex := jstr_req(&t, m, "digest") or_return
			if !valid_id(e.id) || !valid_semver(e.version) {return 0, .Bad_Value}
			if e.digest, ok = hex_digest(hex); !ok {return 0, .Bad_Value}
			e.has_digest = true
		} else if has_id || has_ver || has_dig {
			return 0, .Unknown_Item // a local source is editable and carries no pin
		}
		for i in 0 ..< n {
			if out[i].key == e.key {return 0, .Duplicate}
		}
		out[n] = e
		n += 1
	}
	return n, .None
}

// -- editable index --------------------------------------------------------

@(private)
parse_index :: proc(src: []byte, ix: ^Index, a: mem.Allocator) -> Source_Error {
	t, root := json_parse(src, a) or_return
	defer jtree_destroy(&t)
	top := [?]string{"version", "package_root", "local_root", "sources"}
	if !header_ok(&t, root, top[:], INDEX_VERSION) {return .Bad_Value}
	ix.package_root = jstr_req(&t, root, "package_root") or_return
	ix.local_root = jstr_req(&t, root, "local_root") or_return
	if !valid_name(ix.package_root) || !valid_name(ix.local_root) {return .Bad_Value}
	list := jget(&t, root, "sources")
	if list < 0 || t.nodes[list].kind != .Array {return .Bad_Value}
	if t.nodes[list].count > MAX_SOURCES {return .Budget}
	allowed := [?]string{"key", "kind", "dir", "id", "version", "children", "operations"}
	edges := 0
	for m := t.nodes[list].first; m >= 0; m = t.nodes[m].next {
		if t.nodes[m].kind != .Object || !jonly(&t, m, allowed[:]) {return .Bad_Value}
		s := &ix.sources[ix.n_sources]
		s^ = {}
		s.key = jstr_req(&t, m, "key") or_return
		kind_name := jstr_req(&t, m, "kind") or_return
		s.dir = jstr_req(&t, m, "dir") or_return
		s.id = jstr_req(&t, m, "id") or_return
		s.version = jstr_req(&t, m, "version") or_return
		ok: bool
		if s.kind, ok = parse_kind(kind_name); !ok {return .Unknown_Item}
		if !safe_rel(s.dir) {return .Unsafe_Path}
		if !valid_name(s.key) || !valid_id(s.id) || !valid_semver(s.version) {return .Bad_Value}
		for i in 0 ..< ix.n_sources {
			if ix.sources[i].key == s.key {return .Duplicate}
		}
		kids: [MAX_LIST]string
		s.n_children = jstr_list(&t, m, "children", &kids) or_return
		edges += s.n_children
		if edges > MAX_EDGES {return .Budget}
		for i in 0 ..< s.n_children {
			if !valid_name(kids[i]) {return .Bad_Value}
			s.children[i] = kids[i]
		}
		parse_contracts(&t, m, ix, s) or_return
		ix.n_sources += 1
	}
	return .None
}

@(private)
parse_contracts :: proc(t: ^Jtree, m: int, ix: ^Index, s: ^Index_Source) -> Source_Error {
	s.first = ix.n_contracts
	ops := jget(t, m, "operations")
	if ops < 0 {return .None}
	if t.nodes[ops].kind != .Array {return .Bad_Value}
	allowed := [?]string{"kind", "name", "input", "output"}
	for c := t.nodes[ops].first; c >= 0; c = t.nodes[c].next {
		if ix.n_contracts >= MAX_OPERATIONS - catalog.count() {return .Budget}
		if t.nodes[c].kind != .Object || !jonly(t, c, allowed[:]) {return .Bad_Value}
		kind_name := jstr_req(t, c, "kind") or_return
		k := &ix.contracts[ix.n_contracts]
		k^ = {}
		switch kind_name {
		case "action": k.kind = .Action
		case "command": k.kind = .Command
		case: return .Unknown_Item
		}
		k.name = jstr_req(t, c, "name") or_return
		k.input = jstr_req(t, c, "input") or_return
		k.output = jstr_req(t, c, "output") or_return
		if !valid_name(k.name) || !valid_type_id(k.input) || !valid_type_id(k.output) {return .Bad_Value}
		for i in s.first ..< ix.n_contracts {
			if ix.contracts[i].kind == k.kind && ix.contracts[i].name == k.name {return .Duplicate}
		}
		ix.n_contracts += 1
		s.n_contracts += 1
	}
	return .None
}

// Every indexed source needs exactly one matching host entry, and no entry may stand
// without a source. Nothing is read before this passes.
@(private)
check_origins :: proc(ix: ^Index, pins: []Pin_Entry) -> Source_Error {
	for i in 0 ..< ix.n_sources {
		s := ix.sources[i]
		found := -1
		for p, j in pins {
			if p.key == s.key {found = j}
		}
		if found < 0 {return .Foreign_Origin}
		p := pins[found]
		if p.kind != s.kind || p.dir != s.dir {return .Foreign_Origin}
		if s.dir == INDEX_NAME || s.dir == PINS_NAME {return .Unsafe_Path}
		for j in 0 ..< i {
			if fold_eq(ix.sources[j].dir, s.dir) {return .Duplicate}
		}
	}
	for p in pins {
		found := false
		for i in 0 ..< ix.n_sources {
			if ix.sources[i].key == p.key {found = true}
		}
		if !found {return .Foreign_Origin}
	}
	return .None
}

// -- source files ----------------------------------------------------------

@(private)
Budget_Left :: struct {
	used: int,
}

@(private)
remaining :: proc(b: ^Budget_Left, overhead: int) -> int {
	return MAX_TOTAL_BYTES - b.used - overhead
}

@(private)
put_u64 :: proc(dst: []byte, at: ^int, v: u64) {
	for i in 0 ..< 8 {dst[at^ + i] = u8(v >> (uint(i) * 8))}
	at^ += 8
}

@(private)
put_bytes :: proc(dst: []byte, at: ^int, s: []byte) {
	put_u64(dst, at, u64(len(s)))
	copy(dst[at^:], s)
	at^ += len(s)
}

@(private)
join_rel :: proc(buf: ^[2 * MAX_REL_PATH + 1]u8, dir, file: string) -> string {
	n := copy(buf[:], dir)
	buf[n] = '/'
	n += 1
	n += copy(buf[n:], file)
	return string(buf[:n])
}

@(private)
Entry :: struct {
	path: string,
	data: []byte,
}

@(private)
free_entries :: proc(e: ^[dynamic]Entry, a: mem.Allocator) {
	for x in e {delete(x.data, a)}
	delete(e^)
}

// Read one source: manifest, entrypoints and framed content. The result holds only
// store owned memory.
@(private)
load_source :: proc(
	fs: Fs,
	l: ^Loaded,
	ix: ^Index,
	i: int,
	budget: ^Budget_Left,
	ops_left: int,
	a: mem.Allocator,
) -> (
	err: Source_Error,
) {
	s := ix.sources[i]
	path_buf: [2 * MAX_REL_PATH + 1]u8
	limit := min(MAX_DOC_BYTES, remaining(budget, FRAME_BASE))
	if limit <= 0 {return .Budget}
	manifest := read_rel(fs, join_rel(&path_buf, s.dir, MANIFEST_NAME), limit, a) or_return
	defer delete(manifest, a)
	budget.used += FRAME_BASE + len(manifest)

	id, version, ops, perr := parse_manifest(&l.store, manifest, ops_left, a)
	if perr != .None {return perr}
	defer delete(ops)
	if id != s.id || version != s.version {return .Mismatch}

	// Contracts are keyed by kind and name. None may be missing or left over.
	for o in ops {
		hit := -1
		for j in s.first ..< s.first + s.n_contracts {
			if ix.contracts[j].kind == o.kind && ix.contracts[j].name == o.name {hit = j}
		}
		if hit < 0 || ix.contracts[hit].used {return .Contract}
		ix.contracts[hit].used = true
	}
	for j in s.first ..< s.first + s.n_contracts {
		if !ix.contracts[j].used {return .Contract}
	}

	entries := make([dynamic]Entry, a)
	defer free_entries(&entries, a)
	for o in ops {
		seen := false
		for e in entries {
			if e.path == o.entrypoint {seen = true}
		}
		if seen {continue}
		cost := FRAME_ENTRY + len(o.entrypoint)
		left := remaining(budget, cost)
		if left < 0 {return .Budget}
		data := read_rel(fs, join_rel(&path_buf, s.dir, o.entrypoint), left, a) or_return
		if _, e := append(&entries, Entry{o.entrypoint, data}); e != nil {
			delete(data, a)
			return .Out_Of_Memory
		}
		budget.used += cost + len(data)
	}

	size := FRAME_BASE + len(manifest)
	for e in entries {size += FRAME_ENTRY + len(e.path) + len(e.data)}
	content, cok := store_bytes(&l.store, size, 1)
	if !cok {return .Out_Of_Memory}
	at := 0
	put_u64(content, &at, CONTENT_VERSION)
	put_bytes(content, &at, manifest)
	put_u64(content, &at, u64(len(entries)))
	for e in entries {
		put_bytes(content, &at, transmute([]byte)e.path)
		put_bytes(content, &at, e.data)
	}

	out := &l.sources[i]
	ok: bool
	if out.key, ok = store_str(&l.store, s.key); !ok {return .Out_Of_Memory}
	if out.id, ok = store_str(&l.store, s.id); !ok {return .Out_Of_Memory}
	if out.version, ok = store_str(&l.store, s.version); !ok {return .Out_Of_Memory}
	if l.dirs[i], ok = store_str(&l.store, s.dir); !ok {return .Out_Of_Memory}
	out.kind = s.kind
	out.content = content
	if s.n_children > 0 {
		if out.children, ok = store_strs(&l.store, s.children[:s.n_children]); !ok {return .Out_Of_Memory}
	}
	return external_ops(l, ix, i, ops[:])
}

@(private)
external_ops :: proc(l: ^Loaded, ix: ^Index, i: int, ops: []Manifest_Op) -> Source_Error {
	if len(ops) == 0 {return .None}
	s := ix.sources[i]
	meta, ok := store_slice(&l.store, Manifest_Op, len(ops))
	if !ok {return .Out_Of_Memory}
	copy(meta, ops)
	l.meta[i] = meta
	ext: []External_Op
	if ext, ok = store_slice(&l.store, External_Op, len(ops)); !ok {return .Out_Of_Memory}
	for m, k in ops {
		c: Contract
		for j in s.first ..< s.first + s.n_contracts {
			if ix.contracts[j].kind == m.kind && ix.contracts[j].name == m.name {c = ix.contracts[j]}
		}
		e := External_Op {
			kind    = m.kind,
			name    = m.name,
			scopes  = m.scopes,
			aliases = m.aliases,
		}
		if e.input, ok = store_str(&l.store, c.input); !ok {return .Out_Of_Memory}
		if e.output, ok = store_str(&l.store, c.output); !ok {return .Out_Of_Memory}
		if len(m.flags) > 0 {
			if e.args, ok = store_slice(&l.store, Arg_Spec, len(m.flags)); !ok {return .Out_Of_Memory}
			for f, n in m.flags {
				e.args[n] = Arg_Spec {
					name       = f.name,
					kind       = f.takes_value ? .Text : .Flag,
					repeatable = f.repeatable,
				}
			}
		}
		ext[k] = e
	}
	l.sources[i].ops = ext
	return .None
}

@(private)
workflow_reserved :: proc(name: string, reserved: []string) -> bool {
	if len(name) >= 5 && name[:5] == "kaiba" {return true}
	for i in 0 ..< catalog.count() {
		d, _ := catalog.at(i)
		if name == d.id || name == d.verb {return true}
	}
	for r in reserved {
		if name == r {return true}
	}
	return false
}

// Workflow IDs share one namespace across every parent, visible or not.
@(private)
check_workflows :: proc(l: ^Loaded, reserved: []string) -> Source_Error {
	for a, ai in l.meta {
		for oa, oi in a {
			for wa, wi in oa.workflows {
				if workflow_reserved(wa, reserved) {return .Duplicate}
				for b, bi in l.meta {
					for ob, oj in b {
						for wb, wj in ob.workflows {
							if (ai != bi || oi != oj || wi != wj) && wa == wb {return .Duplicate}
						}
					}
				}
			}
		}
	}
	return .None
}

// Release everything the set owns. Safe on a zero or failed set.
close_loaded :: proc(l: ^Loaded) {
	a := l.store.alloc
	delete(l.sources, a)
	delete(l.pins, a)
	delete(l.meta, a)
	delete(l.dirs, a)
	store_close(&l.store)
	l^ = {}
}

// Read and validate the whole source set. On failure nothing is returned and every
// partial allocation is released. Plugin code is never executed.
load :: proc(fs: Fs, reserved: []string = nil, allocator := context.allocator) -> (l: Loaded, err: Source_Error) {
	l.store.alloc = allocator
	l.store.blocks = make([dynamic][]byte, 0, 0, allocator)
	err = load_into(&l, fs, reserved, allocator)
	if err != .None {
		close_loaded(&l)
		return {}, err
	}
	return l, .None
}

@(private)
load_into :: proc(l: ^Loaded, fs: Fs, reserved: []string, a: mem.Allocator) -> Source_Error {
	index_bytes := read_rel(fs, INDEX_NAME, MAX_DOC_BYTES, a) or_return
	defer delete(index_bytes, a)
	pin_bytes := read_rel(fs, PINS_NAME, MAX_DOC_BYTES, a) or_return
	defer delete(pin_bytes, a)

	entries: [MAX_SOURCES]Pin_Entry
	n_pins := parse_pins(pin_bytes, &entries, a) or_return
	ix := new(Index, a)
	if ix == nil {return .Out_Of_Memory}
	defer free(ix, a)
	parse_index(index_bytes, ix, a) or_return
	check_origins(ix, entries[:n_pins]) or_return

	n := ix.n_sources
	ok: bool
	if l.sources, ok = make_slice_ok(Source, n, a); !ok {return .Out_Of_Memory}
	if l.meta, ok = make_slice_ok([]Manifest_Op, n, a); !ok {return .Out_Of_Memory}
	if l.dirs, ok = make_slice_ok(string, n, a); !ok {return .Out_Of_Memory}
	if l.package_root, ok = store_str(&l.store, ix.package_root); !ok {return .Out_Of_Memory}
	if l.local_root, ok = store_str(&l.store, ix.local_root); !ok {return .Out_Of_Memory}

	budget: Budget_Left
	ops_left := MAX_OPERATIONS - catalog.count()
	for i in 0 ..< n {
		load_source(fs, l, ix, i, &budget, ops_left, a) or_return
		ops_left -= len(l.sources[i].ops)
	}

	pins: [MAX_SOURCES]Pin
	np := 0
	for i in 0 ..< n {
		if l.sources[i].kind != .Package {continue}
		for e in entries[:n_pins] {
			if e.key != l.sources[i].key {continue}
			pins[np] = Pin{l.sources[i].key, .Package, "", "", e.digest}
			if pins[np].id, ok = store_str(&l.store, e.id); !ok {return .Out_Of_Memory}
			if pins[np].version, ok = store_str(&l.store, e.version); !ok {return .Out_Of_Memory}
			np += 1
		}
	}
	if l.pins, ok = make_slice_ok(Pin, np, a); !ok {return .Out_Of_Memory}
	copy(l.pins, pins[:np])
	return check_workflows(l, reserved)
}

@(private)
make_slice_ok :: proc($T: typeid, n: int, a: mem.Allocator) -> (out: []T, ok: bool) {
	if n == 0 {return nil, true}
	s, err := make([]T, n, a)
	return s, err == nil
}

// The compile input for a loaded set. It borrows from `l` and `reserved`.
loaded_input :: proc(l: ^Loaded, platform: catalog.Platform, reserved: []string) -> Input {
	return Input{platform = platform, package_root = l.package_root, local_root = l.local_root, sources = l.sources, pins = l.pins, reserved = reserved}
}

// Load and compile in one step. `detail` carries the compile error when `err` is
// Compile. The result is an empty owner on any failure.
open_service :: proc(fs: Fs, platform: catalog.Platform, reserved: []string = nil, allocator := context.allocator) -> (s: Service, err: Source_Error, detail: Error) {
	l, lerr := load(fs, reserved, allocator)
	if lerr != .None {return {}, lerr, .None}
	c, cerr := compile(loaded_input(&l, platform, reserved), allocator)
	if cerr != .None {
		close_loaded(&l)
		if cerr == .Out_Of_Memory {return {}, .Out_Of_Memory, cerr}
		return {}, .Compile, cerr
	}
	return Service{loaded = l, catalog = c}, .None, .None
}

close_service :: proc(s: ^Service) {
	close(&s.catalog)
	close_loaded(&s.loaded)
	s^ = {}
}

// Public recheck. Recompile from fresh material and compare against the selection and
// the grants now in force. A changed, missing or unreadable source, a foreign origin or
// a pin mismatch is stale. Only allocation failure is internal. Nothing is dispatched.
preflight :: proc(
	fs: Fs,
	platform: catalog.Platform,
	reserved: []string,
	sel: Selection,
	granted: Scopes,
	allocator := context.allocator,
) -> Preflight {
	svc, err, _ := open_service(fs, platform, reserved, allocator)
	if err == .Out_Of_Memory {return .Internal}
	if err != .None {return .Stale}
	defer close_service(&svc)
	switch recheck(sel, &svc.catalog, granted) {
	case .Eligible: return .Eligible
	case .Denied: return .Denied
	case .Stale: return .Stale
	case .External: return .External
	case .Unavailable: return .Unavailable
	}
	return .Internal
}

// A read-only view into one compiled external row. All slices and metadata
// borrow the Service until close_service. The view grants no execution rights.
Selected_Entry :: struct {
	source: ^Source,
	operation: ^Manifest_Op,
	bytes: []byte,
}

@(private)
frame_number :: proc(rest: ^[]byte) -> (value: u64, ok: bool) {
	if len(rest^) < 8 {return 0, false}
	for i in 0 ..< 8 {value |= u64(rest^[i]) << (8 * uint(i))}
	rest^ = rest^[8:]
	return value, true
}

@(private)
frame_bytes :: proc(rest: ^[]byte, limit: int) -> ([]byte, bool) {
	size, ok := frame_number(rest)
	if !ok || size > u64(min(limit, len(rest^))) {return nil, false}
	out := rest^[:int(size)]
	rest^ = rest^[int(size):]
	return out, true
}

// Walk only bounded, fully framed data and match the complete declared path.
// Source and operation positions are checked against both parallel tables.
selected_entry :: proc(svc: ^Service, row_index: int) -> (Selected_Entry, bool) {
	if svc == nil || row_index < 0 || row_index >= len(svc.catalog.rows) {return {}, false}
	row := svc.catalog.rows[row_index]
	loaded := &svc.loaded
	if row.origin != .External || len(loaded.sources) > MAX_SOURCES ||
	   len(loaded.meta) != len(loaded.sources) {return {}, false}
	first := strings.index_byte(row.id, '/')
	if first <= 0 {return {}, false}
	tail := row.id[first+1:]
	second := strings.index_byte(tail, '/')
	if second <= 0 {return {}, false}
	source_id, kind_name, name := row.id[:first], tail[:second], tail[second+1:]
	for &source, si in loaded.sources {
		if source.id != source_id {continue}
		if len(source.ops) > MAX_OPERATIONS || len(loaded.meta[si]) != len(source.ops) {return {}, false}
		for op, oi in source.ops {
			if op.name != name || op_kind_name(op.kind) != kind_name {continue}
			meta := &loaded.meta[si][oi]
			if meta.name != op.name || meta.kind != op.kind || meta.entrypoint == "" ||
			   op.input != row.input || op.output != row.output || op.scopes != row.required {
				return {}, false
			}
			digest, hashed := source_digest_of(loaded.sources, source.key)
			if !hashed || digest != row.origin_digest {return {}, false}
			data, framed := entry_frame(source.content, meta.entrypoint)
			if !framed {return {}, false}
			return {&source, meta, data}, true
		}
	}
	return {}, false
}

@(private)
entry_frame :: proc(content: []byte, path: string) -> ([]byte, bool) {
	if len(content) > MAX_TOTAL_BYTES {return nil, false}
	rest := content
	version, ok := frame_number(&rest)
	if !ok || version != CONTENT_VERSION {return nil, false}
	if _, valid := frame_bytes(&rest, MAX_DOC_BYTES); !valid {return nil, false}
	count, counted := frame_number(&rest)
	if !counted || count > MAX_OPERATIONS {return nil, false}
	data: []byte
	found := false
	for _ in 0 ..< int(count) {
		name, named := frame_bytes(&rest, MAX_REL_PATH)
		entry, read := frame_bytes(&rest, MAX_TOTAL_BYTES)
		if !named || !read || !safe_rel(string(name)) {return nil, false}
		if string(name) == path {
			if found {return nil, false}
			data, found = entry, true
		}
	}
	if !found || len(rest) != 0 {return nil, false}
	return data, true
}
