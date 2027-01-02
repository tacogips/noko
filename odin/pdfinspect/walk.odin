package pdfinspect

// Semantic walk over the parsed objects: catalog, page tree, name trees,
// annotations, resources, images and embedded files. Only understood
// shapes are accepted. Visits are tracked per object so a shared or cyclic
// reference is refused. Reference visits are charged as tokens.

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
Walk :: struct {
	p:        ^Parser,
	a:        mem.Allocator,
	atts:     [dynamic]Attachment,
	imgs:     [dynamic]Image,
	dests:    [dynamic]u32,
	last_key: [dynamic]u8,
	seen:     []bool,
	is_page:  []bool,
	pages:    u64,
	have_key: bool,
}

@(private)
walk_destroy :: proc(w: ^Walk) {
	delete(w.atts)
	delete(w.imgs)
	delete(w.dests)
	delete(w.last_key)
	if w.seen != nil {
		delete(w.seen, w.a)
	}
	if w.is_page != nil {
		delete(w.is_page, w.a)
	}
}

// Frees the strings held by rows that were never handed to the caller.
@(private)
walk_discard :: proc(w: ^Walk) {
	for att in w.atts {
		delete(att.name, w.a)
		if att.has_subtype {
			delete(att.subtype, w.a)
		}
	}
	clear(&w.atts)
}

@(private)
fail_of :: proc(w: ^Walk, fallback: Failure) -> Failure {
	if w.p.fail.status != .Ok {
		return w.p.fail
	}
	return fallback
}

// Follows a reference to a live dictionary object.
@(private)
ref_dict :: proc(w: ^Walk, node: u32, f: Finding) -> (num: u32, d: u32, fail: Failure) {
	n, ok := resolve(w.p, node)
	if !ok {
		return 0, 0, w.p.fail
	}
	root := w.p.objs[n].root
	if w.p.nodes[root].kind != .Dict {
		return 0, 0, damaged(f)
	}
	return n, root, {}
}

@(private)
number_milli :: proc(p: ^Parser, idx: u32) -> (v: i64, ok: bool) {
	n := p.nodes[idx]
	switch n.kind {
	case .Int:
		if n.i > 10_000_000 || n.i < -10_000_000 {
			return 0, false
		}
		return n.i * 1000, true
	case .Real:
		return n.i, n.i <= 10_000_000_000 && n.i >= -10_000_000_000
	case .None, .Null, .Bool, .Name, .Str, .Ref, .Array, .Dict:
	}
	return 0, false
}

@(private)
box_ok :: proc(p: ^Parser, idx: u32) -> bool {
	if p.nodes[idx].kind != .Array {
		return false
	}
	items := array_items(p, idx)
	if len(items) != 4 {
		return false
	}
	v: [4]i64
	for item, k in items {
		x, ok := number_milli(p, item)
		if !ok {
			return false
		}
		v[k] = x
	}
	return v[0] != v[2] && v[1] != v[3]
}

@(private)
sb_push :: proc(sb: ^strings.Builder, c: u8) -> bool {
	_, err := append(&sb.buf, c)
	return err == nil
}

// PDF text string: ASCII or UTF-16BE with a byte order mark. The result is
// strict UTF-8 without control characters.
@(private)
text_utf8 :: proc(w: ^Walk, idx: u32) -> (s: string, f: Failure) {
	p := w.p
	n := p.nodes[idx]
	if n.kind != .Str {
		return "", damaged(.Text_String)
	}
	raw := pool_bytes(p, n)
	if len(raw) == 0 {
		return "", damaged(.Text_String)
	}
	sb := strings.builder_make(0, 0, w.a)
	if len(raw) >= 2 && raw[0] == 0xFE && raw[1] == 0xFF {
		body := raw[2:]
		if len(body) == 0 || len(body) % 2 != 0 {
			strings.builder_destroy(&sb)
			return "", damaged(.Text_String)
		}
		k := 0
		for k < len(body) {
			u := rune(body[k]) << 8 | rune(body[k + 1])
			k += 2
			r := u
			if u >= 0xD800 && u <= 0xDBFF {
				if k + 1 >= len(body) {
					strings.builder_destroy(&sb)
					return "", damaged(.Text_String)
				}
				lo := rune(body[k]) << 8 | rune(body[k + 1])
				if lo < 0xDC00 || lo > 0xDFFF {
					strings.builder_destroy(&sb)
					return "", damaged(.Text_String)
				}
				k += 2
				r = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
			} else if u >= 0xDC00 && u <= 0xDFFF {
				strings.builder_destroy(&sb)
				return "", damaged(.Text_String)
			}
			if r < 0x20 || r == 0x7F || r == 0xFFFE || r == 0xFFFF || (r >= 0x80 && r < 0xA0) {
				strings.builder_destroy(&sb)
				return "", damaged(.Text_String)
			}
			enc, size := utf8.encode_rune(r)
			if len(sb.buf) + size > MAX_NAME {
				strings.builder_destroy(&sb)
				return "", limited(.Name)
			}
			for c in enc[:size] {
				if !sb_push(&sb, c) {
					strings.builder_destroy(&sb)
					return "", Failure{status = .No_Memory}
				}
			}
		}
	} else {
		if len(raw) > MAX_NAME {
			strings.builder_destroy(&sb)
			return "", limited(.Name)
		}
		for c in raw {
			if c < 0x20 || c > 0x7E {
				strings.builder_destroy(&sb)
				return "", damaged(.Text_String)
			}
			if !sb_push(&sb, c) {
				strings.builder_destroy(&sb)
				return "", Failure{status = .No_Memory}
			}
		}
	}
	if len(sb.buf) == 0 {
		strings.builder_destroy(&sb)
		return "", damaged(.Text_String)
	}
	// The builder buffer is the owned result. Shrink it to its exact size.
	out, err := strings.clone(string(sb.buf[:]), w.a)
	strings.builder_destroy(&sb)
	if err != nil {
		return "", Failure{status = .No_Memory}
	}
	return out, {}
}

@(private)
spend_inventory :: proc(w: ^Walk) -> Failure {
	if !spend(&w.p.budget.inventory, 1, MAX_INVENTORY) {
		return limited(.Inventory)
	}
	return {}
}

// --- embedded files -------------------------------------------------------------------

@(private)
add_attachment :: proc(w: ^Walk, fs_node: u32, source: Source, tree_key: u32, has_key: bool) -> Failure {
	p := w.p
	d: u32
	if p.nodes[fs_node].kind == .Dict {
		d = fs_node
	} else {
		_, dd, f := ref_dict(w, fs_node, .Filespec)
		if f.status != .Ok {
			return f
		}
		d = dd
	}
	if _, remote := dict_find(p, d, "FS"); remote {
		return unsupported(.Unsupported_Action)
	}
	if !dict_only(p, d, {"Type", "F", "UF", "EF", "Desc"}) {
		return damaged(.Filespec)
	}
	if tv, has := dict_find(p, d, "Type"); has && !node_is_name(p, tv, "Filespec") {
		return damaged(.Filespec)
	}
	name_node: u32
	have_name := false
	if uf, has := dict_find(p, d, "UF"); has {
		name_node, have_name = uf, true
	} else if ff, hasf := dict_find(p, d, "F"); hasf {
		name_node, have_name = ff, true
	} else if has_key {
		name_node, have_name = tree_key, true
	}
	if !have_name {
		return damaged(.Filespec)
	}
	ef, has_ef := dict_find(p, d, "EF")
	if !has_ef || p.nodes[ef].kind != .Dict || !dict_only(p, ef, {"F"}) {
		return damaged(.Filespec)
	}
	sref, has_s := dict_find(p, ef, "F")
	if !has_s {
		return damaged(.Filespec)
	}
	sn, sok := resolve(p, sref)
	if !sok {
		return p.fail
	}
	return finish_attachment(w, sn, name_node, source)
}

@(private)
finish_attachment :: proc(w: ^Walk, sn: u32, name_node: u32, source: Source) -> Failure {
	p := w.p
	o := p.objs[sn]
	if !o.stream {
		return damaged(.Filespec)
	}
	sd := o.root
	if !dict_only(p, sd, {"Type", "Subtype", "Length", "Filter", "Params"}) {
		return damaged(.Filespec)
	}
	if tv, has := dict_find(p, sd, "Type"); has && !node_is_name(p, tv, "EmbeddedFile") {
		return damaged(.Filespec)
	}
	if pv, has := dict_find(p, sd, "Params"); has {
		if p.nodes[pv].kind != .Dict || !dict_only(p, pv, {"Size"}) {
			return damaged(.Filespec)
		}
		if sz, hs := dict_find(p, pv, "Size"); hs {
			size, iok := node_int(p, sz)
			if !iok || size < 0 || u64(size) != o.dec {
				return damaged(.Embedded_Size)
			}
		}
	}
	if f := spend_inventory(w); f.status != .Ok {
		return f
	}
	if f := charge_stream(p.budget, u64(o.s_len), o.dec); f.status != .Ok {
		return f
	}
	name, nf := text_utf8(w, name_node)
	if nf.status != .Ok {
		return nf
	}
	row := Attachment {
		index   = len(w.atts),
		source  = source,
		name    = name,
		flate   = o.flate,
		enc_off = u64(o.s_off),
		enc_len = u64(o.s_len),
		decoded = o.dec,
		obj     = sn,
		gen     = u32(o.gen),
	}
	if sv, has := dict_find(p, sd, "Subtype"); has {
		sn_node := p.nodes[sv]
		if sn_node.kind != .Name {
			delete(name, w.a)
			return damaged(.Filespec)
		}
		sub := pool_bytes(p, sn_node)
		for c in sub {
			if c < 0x21 || c > 0x7E {
				delete(name, w.a)
				return damaged(.Text_String)
			}
		}
		cloned, err := strings.clone(string(sub), w.a)
		if err != nil {
			delete(name, w.a)
			return Failure{status = .No_Memory}
		}
		row.subtype = cloned
		row.has_subtype = true
	}
	if _, err := append(&w.atts, row); err != nil {
		delete(name, w.a)
		if row.has_subtype {
			delete(row.subtype, w.a)
		}
		return Failure{status = .No_Memory}
	}
	return {}
}

@(private)
bytes_less :: proc(a, b: []u8) -> bool {
	n := min(len(a), len(b))
	for k in 0 ..< n {
		if a[k] != b[k] {
			return a[k] < b[k]
		}
	}
	return len(a) < len(b)
}

// One node of the EmbeddedFiles name tree. Leaf keys must not decrease.
@(private)
walk_name_tree :: proc(w: ^Walk, num: u32, d: u32, depth: int, is_root: bool) -> Failure {
	p := w.p
	if depth > MAX_DEPTH {
		return limited(.Depth)
	}
	if w.seen[num] {
		return damaged(.Name_Tree)
	}
	w.seen[num] = true
	if !dict_only(p, d, {"Names", "Kids", "Limits"}) {
		return damaged(.Name_Tree)
	}
	lo, hi: []u8
	has_limits := false
	if lv, has := dict_find(p, d, "Limits"); has {
		if is_root || p.nodes[lv].kind != .Array {
			return damaged(.Name_Tree)
		}
		items := array_items(p, lv)
		if len(items) != 2 || p.nodes[items[0]].kind != .Str || p.nodes[items[1]].kind != .Str {
			return damaged(.Name_Tree)
		}
		lo, hi = pool_bytes(p, p.nodes[items[0]]), pool_bytes(p, p.nodes[items[1]])
		if bytes_less(hi, lo) {
			return damaged(.Name_Tree)
		}
		has_limits = true
	}
	nv, has_names := dict_find(p, d, "Names")
	kv, has_kids := dict_find(p, d, "Kids")
	if has_names == has_kids {
		return damaged(.Name_Tree)
	}
	if has_kids {
		if p.nodes[kv].kind != .Array || p.nodes[kv].j == 0 {
			return damaged(.Name_Tree)
		}
		for kid in array_items(p, kv) {
			kn, kd, f := ref_dict(w, kid, .Name_Tree)
			if f.status != .Ok {
				return f
			}
			if f2 := walk_name_tree(w, kn, kd, depth + 1, false); f2.status != .Ok {
				return f2
			}
		}
		return {}
	}
	if p.nodes[nv].kind != .Array {
		return damaged(.Name_Tree)
	}
	items := array_items(p, nv)
	if len(items) % 2 != 0 {
		return damaged(.Name_Tree)
	}
	for k := 0; k < len(items); k += 2 {
		key_node := p.nodes[items[k]]
		if key_node.kind != .Str {
			return damaged(.Name_Tree)
		}
		key := pool_bytes(p, key_node)
		if has_limits && (bytes_less(key, lo) || bytes_less(hi, key)) {
			return damaged(.Name_Tree)
		}
		if w.have_key && bytes_less(key, w.last_key[:]) {
			return damaged(.Name_Tree)
		}
		clear(&w.last_key)
		if _, err := append(&w.last_key, ..key); err != nil {
			return Failure{status = .No_Memory}
		}
		w.have_key = true
		if f := add_attachment(w, items[k + 1], .Tree, items[k], true); f.status != .Ok {
			return f
		}
	}
	return {}
}

@(private)
walk_names :: proc(w: ^Walk, names: u32) -> Failure {
	p := w.p
	d := names
	if p.nodes[names].kind == .Ref {
		_, dd, f := ref_dict(w, names, .Name_Tree)
		if f.status != .Ok {
			return f
		}
		d = dd
	}
	if p.nodes[d].kind != .Dict {
		return damaged(.Name_Tree)
	}
	if _, js := dict_find(p, d, "JavaScript"); js {
		return unsupported(.Unsupported_Action)
	}
	if !dict_only(p, d, {"EmbeddedFiles"}) {
		return unsupported(.Unsupported_Content)
	}
	ev, has := dict_find(p, d, "EmbeddedFiles")
	if !has {
		return {}
	}
	if p.nodes[ev].kind == .Dict {
		// A direct root has no object number to mark. Use slot 0, never live.
		return walk_name_tree(w, 0, ev, 0, true)
	}
	rn, rd, f := ref_dict(w, ev, .Name_Tree)
	if f.status != .Ok {
		return f
	}
	return walk_name_tree(w, rn, rd, 0, true)
}

// --- images and annotations -----------------------------------------------------------

@(private)
add_image :: proc(w: ^Walk, page: u32, sn: u32) -> Failure {
	p := w.p
	o := p.objs[sn]
	if !o.stream {
		return damaged(.Resource)
	}
	d := o.root
	if st, has := dict_find(p, d, "Subtype"); !has || !node_is_name(p, st, "Image") {
		return unsupported(.Unsupported_Image)
	}
	if !dict_only(p, d, {"Type", "Subtype", "Width", "Height", "BitsPerComponent", "ColorSpace", "Filter", "Length"}) {
		return unsupported(.Unsupported_Image)
	}
	if tv, has := dict_find(p, d, "Type"); has && !node_is_name(p, tv, "XObject") {
		return damaged(.Resource)
	}
	wv, hw := dict_find(p, d, "Width")
	hv, hh := dict_find(p, d, "Height")
	bv, hb := dict_find(p, d, "BitsPerComponent")
	cv, hc := dict_find(p, d, "ColorSpace")
	if !hw || !hh || !hb || !hc {
		return damaged(.Resource)
	}
	width, wok := node_int(p, wv)
	height, hok := node_int(p, hv)
	bits, bok := node_int(p, bv)
	if !wok || !hok || !bok || width < 1 || height < 1 || width > 1 << 20 || height > 1 << 20 {
		return damaged(.Resource)
	}
	if bits != 8 {
		return unsupported(.Unsupported_Image)
	}
	color: Color
	comps: u64
	switch {
	case node_is_name(p, cv, "DeviceGray"):
		color, comps = .Gray, 1
	case node_is_name(p, cv, "DeviceRGB"):
		color, comps = .RGB, 3
	case:
		return unsupported(.Unsupported_Image)
	}
	need := u64(width) * u64(height) * comps
	if need > MAX_STREAM {
		return limited(.Stream)
	}
	if need != o.dec {
		return damaged(.Image_Length)
	}
	if f := spend_inventory(w); f.status != .Ok {
		return f
	}
	if f := charge_stream(p.budget, u64(o.s_len), o.dec); f.status != .Ok {
		return f
	}
	row := Image {
		index   = len(w.imgs),
		page    = page,
		obj     = sn,
		gen     = u32(o.gen),
		width   = u32(width),
		height  = u32(height),
		color   = color,
		flate   = o.flate,
		enc_off = u64(o.s_off),
		enc_len = u64(o.s_len),
		decoded = o.dec,
	}
	if _, err := append(&w.imgs, row); err != nil {
		return Failure{status = .No_Memory}
	}
	return {}
}

@(private)
Res_Key :: struct {
	key: []u8,
	ref: u32,
}

@(private)
walk_resources :: proc(w: ^Walk, page: u32, res: u32) -> Failure {
	p := w.p
	if p.nodes[res].kind != .Dict || !dict_only(p, res, {"XObject", "ProcSet"}) {
		return unsupported(.Unsupported_Content)
	}
	if ps, has_ps := dict_find(p, res, "ProcSet"); has_ps && p.nodes[ps].kind != .Array {
		return damaged(.Resource)
	}
	xo, has := dict_find(p, res, "XObject")
	if !has {
		return {}
	}
	if p.nodes[xo].kind != .Dict {
		return damaged(.Resource)
	}
	n := p.nodes[xo]
	keys := make([]Res_Key, int(n.j), w.a)
	if keys == nil && n.j > 0 {
		return Failure{status = .No_Memory}
	}
	defer delete(keys, w.a)
	for k in 0 ..< int(n.j) {
		keys[k] = Res_Key {
			key = pool_bytes(p, p.nodes[p.items[int(n.i) + 2 * k]]),
			ref = p.items[int(n.i) + 2 * k + 1],
		}
	}
	slice.sort_by(keys, proc(x, y: Res_Key) -> bool {return bytes_less(x.key, y.key)})
	for rk in keys {
		sn, ok := resolve(p, rk.ref)
		if !ok {
			return p.fail
		}
		if f := add_image(w, page, sn); f.status != .Ok {
			return f
		}
	}
	return {}
}

@(private)
walk_annots :: proc(w: ^Walk, annots: u32) -> Failure {
	p := w.p
	if p.nodes[annots].kind != .Array {
		return damaged(.Annotation)
	}
	for item in array_items(p, annots) {
		_, d, f := ref_dict(w, item, .Annotation)
		if f.status != .Ok {
			return f
		}
		if _, act := dict_find(p, d, "A"); act {
			return unsupported(.Unsupported_Action)
		}
		if _, act := dict_find(p, d, "AA"); act {
			return unsupported(.Unsupported_Action)
		}
		st, has := dict_find(p, d, "Subtype")
		if !has {
			return damaged(.Annotation)
		}
		switch {
		case node_is_name(p, st, "Link"):
			if !dict_only(p, d, {"Type", "Subtype", "Rect", "Dest", "Border", "F"}) {
				return unsupported(.Unsupported_Action)
			}
			dv, hd := dict_find(p, d, "Dest")
			if !hd || p.nodes[dv].kind != .Array {
				return unsupported(.Unsupported_Action)
			}
			items := array_items(p, dv)
			if len(items) < 2 || p.nodes[items[0]].kind != .Ref || p.nodes[items[1]].kind != .Name {
				return damaged(.Annotation)
			}
			target, ok := resolve(p, items[0])
			if !ok {
				return p.fail
			}
			if _, err := append(&w.dests, target); err != nil {
				return Failure{status = .No_Memory}
			}
		case node_is_name(p, st, "FileAttachment"):
			if !dict_only(p, d, {"Type", "Subtype", "Rect", "FS", "Contents", "Name", "F"}) {
				return unsupported(.Unsupported_Content)
			}
			fs, hf := dict_find(p, d, "FS")
			if !hf {
				return damaged(.Annotation)
			}
			if f2 := add_attachment(w, fs, .Annotation, 0, false); f2.status != .Ok {
				return f2
			}
		case:
			return unsupported(.Unsupported_Action)
		}
	}
	return {}
}

@(private)
walk_leaf :: proc(w: ^Walk, d: u32, page_no: u32) -> Failure {
	p := w.p
	if !dict_only(p, d, {"Type", "Parent", "MediaBox", "CropBox", "Resources", "Contents", "Annots", "Rotate"}) {
		return unsupported(.Unsupported_Content)
	}
	mb, has := dict_find(p, d, "MediaBox")
	if !has || !box_ok(p, mb) {
		return damaged(.Page_Box)
	}
	if cb, hc := dict_find(p, d, "CropBox"); hc && !box_ok(p, cb) {
		return damaged(.Page_Box)
	}
	if rv, hr := dict_find(p, d, "Rotate"); hr {
		r, ok := node_int(p, rv)
		if !ok || r % 90 != 0 {
			return damaged(.Page_Box)
		}
	}
	if cv, hc := dict_find(p, d, "Contents"); hc {
		if p.nodes[cv].kind == .Array {
			return unsupported(.Unsupported_Content)
		}
		cn, ok := resolve(p, cv)
		if !ok {
			return p.fail
		}
		if !p.objs[cn].stream {
			return damaged(.Resource)
		}
	}
	if res, hr := dict_find(p, d, "Resources"); hr {
		if f := walk_resources(w, page_no, res); f.status != .Ok {
			return f
		}
	}
	if an, ha := dict_find(p, d, "Annots"); ha {
		if f := walk_annots(w, an); f.status != .Ok {
			return f
		}
	}
	return {}
}

@(private)
walk_pages :: proc(w: ^Walk, num: u32, d: u32, parent: u32, depth: int) -> (count: u64, f: Failure) {
	p := w.p
	if depth > MAX_DEPTH {
		return 0, limited(.Depth)
	}
	if w.seen[num] {
		return 0, damaged(.Page_Cycle)
	}
	w.seen[num] = true
	tv, has := dict_find(p, d, "Type")
	if !has {
		return 0, damaged(.Page_Tree)
	}
	pv, has_parent := dict_find(p, d, "Parent")
	if parent == 0 && has_parent {
		return 0, damaged(.Page_Tree)
	}
	if parent != 0 {
		if !has_parent {
			return 0, damaged(.Page_Tree)
		}
		pn, ok := resolve(p, pv)
		if !ok {
			return 0, p.fail
		}
		if pn != parent {
			return 0, damaged(.Page_Tree)
		}
	}
	if node_is_name(p, tv, "Page") {
		if !spend(&w.pages, 1, MAX_PAGES) {
			return 0, limited(.Pages)
		}
		w.is_page[num] = true
		if lf := walk_leaf(w, d, u32(w.pages)); lf.status != .Ok {
			return 0, lf
		}
		return 1, {}
	}
	if !node_is_name(p, tv, "Pages") || !dict_only(p, d, {"Type", "Parent", "Kids", "Count"}) {
		return 0, damaged(.Page_Tree)
	}
	kv, hk := dict_find(p, d, "Kids")
	cv, hcnt := dict_find(p, d, "Count")
	if !hk || !hcnt || p.nodes[kv].kind != .Array || p.nodes[kv].j == 0 {
		return 0, damaged(.Page_Tree)
	}
	want, cok := node_int(p, cv)
	if !cok || want < 0 {
		return 0, damaged(.Page_Count)
	}
	total: u64
	for kid in array_items(p, kv) {
		kn, kd, rf := ref_dict(w, kid, .Page_Tree)
		if rf.status != .Ok {
			return 0, rf
		}
		c, cf := walk_pages(w, kn, kd, num, depth + 1)
		if cf.status != .Ok {
			return 0, cf
		}
		total += c
	}
	if i64(total) != want {
		return 0, damaged(.Page_Count)
	}
	return total, {}
}

@(private)
walk_document :: proc(w: ^Walk, root_ref: u32) -> Failure {
	p := w.p
	seen, e1 := make([]bool, len(p.objs), w.a)
	if e1 != nil {
		return Failure{status = .No_Memory}
	}
	w.seen = seen
	is_page, e2 := make([]bool, len(p.objs), w.a)
	if e2 != nil {
		return Failure{status = .No_Memory}
	}
	w.is_page = is_page

	_, cat, cf := ref_dict(w, root_ref, .Catalog)
	if cf.status != .Ok {
		return cf
	}
	if _, open := dict_find(p, cat, "OpenAction"); open {
		return unsupported(.Unsupported_Action)
	}
	if _, aa := dict_find(p, cat, "AA"); aa {
		return unsupported(.Unsupported_Action)
	}
	if !dict_only(p, cat, {"Type", "Pages", "Names", "Lang", "Version"}) {
		return unsupported(.Unsupported_Content)
	}
	if tv, has := dict_find(p, cat, "Type"); !has || !node_is_name(p, tv, "Catalog") {
		return damaged(.Catalog)
	}
	pv, hp := dict_find(p, cat, "Pages")
	if !hp {
		return damaged(.Catalog)
	}
	if nv, hn := dict_find(p, cat, "Names"); hn {
		if f := walk_names(w, nv); f.status != .Ok {
			return fail_of(w, f)
		}
	}
	pn, pd, rf := ref_dict(w, pv, .Catalog)
	if rf.status != .Ok {
		return rf
	}
	count, pf := walk_pages(w, pn, pd, 0, 0)
	if pf.status != .Ok {
		return fail_of(w, pf)
	}
	if count == 0 {
		return damaged(.Page_Tree)
	}
	for target in w.dests {
		if !w.is_page[target] {
			return damaged(.Annotation)
		}
	}
	return {}
}
