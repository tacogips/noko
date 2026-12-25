package pdfwrite

// Writes one output from the pages of the opened sources. One queue drives
// everything: the first reference to an object gives it the next number and
// appends it, so references are never followed by recursion. Objects are
// written in number order with a classic xref table.

import "core:compress/deflate"
import "core:mem"

Mode :: enum u8 {
	Full, // one source, every page once in any order, every catalog key
	Subset, // one source, chosen pages, filtered document data
	Merge, // several sources, pages only
}

// `delta` 0 leaves the rotation as it is; 90, 180, 270 and -90 turn the page.
Pick :: struct {
	source: u32,
	page:   u32,
	delta:  i32,
}

Info_Key :: enum u8 {
	Title,
	Author,
	Subject,
	Keywords,
	Creator,
	Producer,
}

// Strings are valid UTF-8 and borrowed.
Info_Edit :: struct {
	clear: bool,
	set:   [Info_Key]Maybe(string),
}

Algorithm :: enum u8 {
	Aes_256,
	Aes_128,
}

// The passwords are borrowed for the call.
Encrypt_Request :: struct {
	algorithm:   Algorithm,
	user, owner: []u8,
	has_owner:   bool,
}

Rng :: struct {
	ctx:  rawptr,
	fill: proc(ctx: rawptr, dst: []u8),
}

Warning :: enum u8 {
	Structure,
	Page_Labels,
	Document_Data,
	Outline,
	Merge_Data,
}

Warnings :: bit_set[Warning;u8]

warning_text :: proc "contextless" (w: Warning) -> string {
	switch w {
	case .Structure:
		return "Structure tree removed because it could not be safely pruned"
	case .Page_Labels:
		return "Page labels removed because the page sequence changed"
	case .Document_Data:
		return "Some document-level data was removed"
	case .Outline:
		return "Malformed outline branch was removed"
	case .Merge_Data:
		return "Bookmarks, forms, names, tags and page labels are not merged"
	}
	return ""
}

Plan :: struct {
	mode:      Mode,
	picks:     []Pick,
	reordered: bool, // drops page labels in Full mode; set by the writer too when the picks are not in order
	info:      Info_Edit,
	encrypt:   ^Encrypt_Request, // nil: plain output
	compress:  bool,
}

// `buf` is owned by the caller after a successful emitter_write.
Output :: struct {
	buf:            [dynamic]u8,
	pages, objects: int,
	warnings:       Warnings,
}

output_destroy :: proc(o: ^Output) {
	delete(o.buf)
	o^ = {}
}

@(private)
Item_Kind :: enum u8 {
	Object,
	Outline,
}

@(private)
Item :: struct {
	source, obj, num: u32,
	kind:             Item_Kind,
	omit:             bool, // an array reached under a key that omits dropped entries
	extra:            u32, // Outline: index in `outline`
}

@(private)
IV_BLOCK :: 4096

when ODIN_TEST {
 Outline_Classification_Count :: int
} else {
 Outline_Classification_Count :: struct {}
}

// One writer for many outputs of the same sources: per object state is reset by
// a serial number, not cleared. Do not copy an initialized Emitter.
Emitter :: struct {
	sources:   []Source, // lifetime: the caller's, until emitter_destroy
	rng:       Rng,
	budget:    ^Budget, // lifetime: the command's budget outlives the emitter
	allocator: mem.Allocator,
	serial:    u32,
	outline_classifications: Outline_Classification_Count,
	resource_scans: Outline_Classification_Count,
	root_type_lookups: Outline_Classification_Count,
	// per source and object: decided in this part, its number (0: dropped),
	// listed by a picked page, visited by a walk
	mark:      [][]u32,
	number:    [][]u32,
	live:      [][]u32,
	seen:      [][]u32,
	uses:      [][]Use,
	queue:     [dynamic]Item,
	offsets:   [dynamic]u64,
	outline:   [dynamic]Outline_Item,
	// scratch for strings and, separately, for stream payloads
	text_in:   [dynamic]u8,
	text_out:  [dynamic]u8,
	text_sealed: [dynamic]u8,
	body_plain:  [dynamic]u8,
	body_packed: [dynamic]u8,
	body_sealed: [dynamic]u8,
	key:         [dynamic]u8, // a destination name being looked up
	ivs:       [IV_BLOCK]u8,
	iv_at:     int,
}

@(private)
Output_Crypt :: struct {
	cipher:       Cipher,
	key:          [32]u8,
	key_len:      int,
	o, u:         [48]u8,
	oe, ue:       [32]u8,
	perms:        [16]u8,
	id:           [16]u8,
	object_key:   [32]u8,
	object_key_n: int,
}

// State of one emitter_write call.
@(private)
Job :: struct {
	e:          ^Emitter,
	plan:       Plan,
	out:        Builder,
	crypt:      Output_Crypt,
	encrypting: bool,
	next:       u32, // the highest number taken
	drained:    int,
	warnings:   Warnings,
}

// Where the value being written comes from.
@(private)
Ctx :: struct {
	src:   u32,
	owner: u32, // the input object holding it, for decryption
	plain: bool, // its strings are not encrypted on their own
	omit:  bool,
}

@(private)
Ref_Result :: enum u8 {
	Null,
	Number,
	Dropped,
}

emitter_destroy :: proc(e: ^Emitter) {
	a := e.allocator
	if a.procedure == nil {
		return
	}
	for list in ([4][][]u32{e.mark, e.number, e.live, e.seen}) {
		for one in list {
			delete(one, a)
		}
		delete(list, a)
	}
	for one in e.uses {
		delete(one, a)
	}
	delete(e.uses, a)
	delete(e.queue)
	delete(e.offsets)
	delete(e.outline)
	delete(e.text_in)
	delete(e.text_out)
	delete(e.text_sealed)
	delete(e.body_plain)
	delete(e.body_packed)
	delete(e.body_sealed)
	delete(e.key)
	wipe(e.ivs[:])
	e^ = {}
}

// `sources` must all be open and stay in place until emitter_destroy. Call
// emitter_destroy whatever the result is.
emitter_init :: proc(e: ^Emitter, sources: []Source, rng: Rng, b: ^Budget, a: mem.Allocator) -> Failure {
	e.sources = sources
	e.rng = rng
	e.budget = b
	e.allocator = a
	e.iv_at = IV_BLOCK
	err: mem.Allocator_Error
	for list in ([4]^[][]u32{&e.mark, &e.number, &e.live, &e.seen}) {
		list^, err = make([][]u32, len(sources), a)
		if err != nil {
			return no_memory()
		}
		for &s, i in sources {
			list^[i], err = make([]u32, len(s.objs), a)
			if err != nil {
				return no_memory()
			}
		}
	}
	e.uses, err = make([][]Use, len(sources), a)
	if err != nil {
		return no_memory()
	}
	for &s, i in sources {
		e.uses[i], err = make([]Use, len(s.objs), a)
		if err != nil {
			return no_memory()
		}
	}
	e.queue, err = make([dynamic]Item, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	e.offsets, err = make([dynamic]u64, 0, 64, a)
	if err != nil {
		return no_memory()
	}
	e.outline, err = make([dynamic]Outline_Item, 0, 0, a)
	if err != nil {
		return no_memory()
	}
	for list in ([7]^[dynamic]u8{&e.text_in, &e.text_out, &e.text_sealed, &e.body_plain, &e.body_packed, &e.body_sealed, &e.key}) {
		list^, err = make([dynamic]u8, 0, 64, a)
		if err != nil {
			return no_memory()
		}
	}
	return nil
}

@(private)
omits :: proc "contextless" (key: []u8) -> bool {
	return name_is(key, "Kids") || name_is(key, "Fields") || name_is(key, "CO") || name_is(key, "Annots") || name_is(key, "AF")
}

// Recursion is on the syntax nesting of one object only, which the parser
// bounds by MAX_DEPTH. References go through `reference`.
@(private)
emit_value :: proc(j: ^Job, c: Ctx, node: u32) -> Failure {
	p := &j.e.sources[c.src].pool
	n := p.nodes[node]
	if j.out.fault != nil {
		return j.out.fault
	}
	switch n.kind {
	case .Raw:
		if is_string(p, node) {
			return emit_string(j, c, n.src)
		}
		put(&j.out, n.src)
	case .Ref:
		num, res := reference(j, c.src, node, c.omit) or_return
		if res == .Number {
			put_ref(&j.out, num)
		} else {
			puts(&j.out, "null")
		}
	case .Array:
		puts(&j.out, "[")
		first := true
		inner := c
		inner.omit = false
		for i in 0 ..< int(n.count) {
			item := p.kids[int(n.first) + i]
			if c.omit && p.nodes[item].kind == .Ref {
				_, res := reference(j, c.src, item, false) or_return
				if res == .Dropped {
					continue
				}
			}
			if !first {
				puts(&j.out, " ")
			}
			first = false
			emit_value(j, inner, item) or_return
		}
		puts(&j.out, "]")
	case .Dict:
		puts(&j.out, "<<")
		emit_entries(j, c, node) or_return
		puts(&j.out, " >>")
	}
	return nil
}

// Whether a later pair of a small dictionary repeats the key at `i`.
@(private)
shadowed :: proc "contextless" (p: ^Pool, d: Node, i: int) -> bool {
	if d.count > 128 {
		return false
	}
	key := p.nodes[p.kids[int(d.first) + i]].src
	for k := i + 2; k + 1 < int(d.count); k += 2 {
		if names_equal(key, p.nodes[p.kids[int(d.first) + k]].src) {
			return true
		}
	}
	return false
}

// " key value", with the omit rule of the key.
@(private)
emit_pair :: proc(j: ^Job, c: Ctx, key, value: u32) -> Failure {
	p := &j.e.sources[c.src].pool
	k := p.nodes[key].src
	puts(&j.out, " ")
	put(&j.out, k)
	puts(&j.out, " ")
	inner := c
	inner.omit = omits(k)
	return emit_value(j, inner, value)
}

// The entries of a dictionary except the keys in `skip`. In subset mode a
// /Dest or a GoTo /A that leads to a removed page is left out.
@(private)
emit_entries :: proc(j: ^Job, c: Ctx, dict: u32, skip: ..string) -> Failure {
	p := &j.e.sources[c.src].pool
	d := p.nodes[dict]
	signature := !is_null(p, dict_find(p, dict, "ByteRange"))
	entry: for i := 0; i + 1 < int(d.count); i += 2 {
		key := p.kids[int(d.first) + i]
		value := p.kids[int(d.first) + i + 1]
		k := p.nodes[key].src
		for name in skip {
			if name_is(k, name) {
				continue entry
			}
		}
		if shadowed(p, d, i) {
			continue
		}
		if j.plan.mode == .Subset {
			if name_is(k, "Dest") {
				target := destination(j, c.src, value) or_return
				if target == .Removed {
					continue
				}
			} else if name_is(k, "A") {
				gone := goto_removed(j, c.src, value) or_return
				if gone {
					continue
				}
			}
		}
		// A signature covers the file bytes; its /Contents is never encrypted.
		if signature && name_is(k, "Contents") && p.nodes[value].kind == .Raw {
			puts(&j.out, " ")
			put(&j.out, k)
			puts(&j.out, " ")
			put(&j.out, p.nodes[value].src)
			continue
		}
		emit_pair(j, c, key, value) or_return
	}
	return nil
}

@(private)
begin_object :: proc(j: ^Job, num, source_obj: u32) -> Failure {
	// Numbers are handed out in the order the objects are written.
	if len(j.e.offsets) + 1 != int(num) {
		return internal()
	}
	offset := u64(len(j.out.buf))
	if PDF_WRITE_MUTANT == 4 {
		offset += 1
	}
	if !push(&j.e.offsets, offset) {
		return no_memory()
	}
	put_u64(&j.out, u64(num))
	puts(&j.out, " 0 obj\n")
	if j.encrypting {
		keyed := source_obj if PDF_WRITE_MUTANT == 5 && source_obj != 0 else num
		j.crypt.object_key, j.crypt.object_key_n = object_key(j.crypt.cipher, j.crypt.key[:j.crypt.key_len], keyed, 0)
	}
	return nil
}

@(private)
end_object :: proc(j: ^Job) -> Failure {
	puts(&j.out, "\nendobj\n")
	return j.out.fault
}

@(private)
emit_stream :: proc(j: ^Job, c: Ctx, obj: u32) -> Failure {
	e := j.e
	s := &e.sources[c.src]
	p := &s.pool
	o := s.objs[obj]
	data := s.data[o.pay_off:o.pay_off + o.pay_len]
	if s.cipher.active {
		clear(&e.body_plain)
		decrypt_payload(s, obj, o.root, data, &e.body_plain) or_return
		data = e.body_plain[:]
	}
	compressed := false
	if j.plan.compress && len(data) >= 64 && is_null(p, dict_find(p, o.root, "Filter")) &&
	   is_null(p, dict_find(p, o.root, "F")) {
		if err := deflate.compress_zlib(&e.body_packed, data, allocator = e.allocator); err != nil {
			return no_memory()
		}
		if len(e.body_packed) < len(data) {
			data = e.body_packed[:]
			compressed = true
		}
	}
	if j.encrypting {
		seal(j, data, &e.body_sealed) or_return
		data = e.body_sealed[:]
	}
	puts(&j.out, "<<")
	if compressed {
		emit_entries(j, c, o.root, "Length", "Filter", "DecodeParms", "DL") or_return
		puts(&j.out, " /Filter /FlateDecode")
	} else {
		emit_entries(j, c, o.root, "Length") or_return
	}
	puts(&j.out, " /Length ")
	put_u64(&j.out, u64(len(data)))
	puts(&j.out, " >>\nstream\n")
	put(&j.out, data)
	puts(&j.out, "\nendstream")
	return nil
}

@(private)
emit_item :: proc(j: ^Job, item: Item) -> Failure {
	s := &j.e.sources[item.source]
	begin_object(j, item.num, item.obj) or_return
	switch item.kind {
	case .Outline:
		emit_outline_item(j, item.source, item.extra) or_return
	case .Object:
		load(s, item.obj, 0) or_return
		o := s.objs[item.obj]
		c := Ctx{src = item.source, owner = item.obj, plain = o.kind == .Member, omit = item.omit}
		if o.kind == .Virtual {
			c.owner = u32(o.at)
			c.plain = s.objs[u32(o.at)].kind == .Member
		}
		if o.stream {
			emit_stream(j, c, item.obj) or_return
		} else {
			emit_value(j, c, o.root) or_return
			// An object that is only a reference hands its uses, also the later
			// ones, to the object it names.
			if s.pool.nodes[o.root].kind == .Ref {
				if target, good := ref_target(s, o.root); good {
					u := use_of(j, item.source, item.obj)
					u.alias, u.target = true, target
					if u.kept {
						note_use(j, item.source, target, false)
					}
					if u.omitted {
						note_use(j, item.source, target, true)
					}
				}
			}
		}
	}
	return end_object(j)
}

@(private)
drain :: proc(j: ^Job) -> Failure {
	for j.drained < len(j.e.queue) {
		// A copy: emitting appends to the queue.
		item := j.e.queue[j.drained]
		j.drained += 1
		emit_item(j, item) or_return
	}
	return nil
}

@(private)
emit_page :: proc(j: ^Job, pick: Pick) -> Failure {
	s := &j.e.sources[pick.source]
	p := &s.pool
	page := s.pages[pick.page]
	o := s.objs[page.obj]
	c := Ctx{src = pick.source, owner = page.obj, plain = o.kind == .Member}
	puts(&j.out, "<< /Type /Page /Parent 2 0 R")
	if j.plan.mode == .Subset {
		emit_entries(j, c, o.root, "Type", "Parent", "MediaBox", "CropBox", "Resources", "Rotate", "B", "StructParents") or_return
	} else {
		emit_entries(j, c, o.root, "Type", "Parent", "MediaBox", "CropBox", "Resources", "Rotate") or_return
	}
	for name, i in INHERITED {
		node := page.inherit[i]
		if node == NULL_NODE || (i == 3 && pick.delta != 0) {
			continue
		}
		puts(&j.out, " /")
		puts(&j.out, name)
		puts(&j.out, " ")
		emit_value(j, c, node) or_return
	}
	if pick.delta != 0 {
		rotate := resolve(s, page.inherit[3]) or_return
		old := i64(0)
		if !is_null(p, rotate) {
			value, good := node_int(p, rotate)
			if !good {
				return damaged("rotate")
			}
			old = value
		}
		angle, good := turn(old, pick.delta)
		if !good {
			return damaged("rotate")
		}
		puts(&j.out, " /Rotate ")
		put_int(&j.out, angle)
	}
	puts(&j.out, " >>")
	return nil
}

@(private)
catalog_full :: proc(j: ^Job, c: Ctx) -> Failure {
	s := &j.e.sources[c.src]
	p := &s.pool
	d := p.nodes[s.catalog]
	for i := 0; i + 1 < int(d.count); i += 2 {
		key := p.kids[int(d.first) + i]
		value := p.kids[int(d.first) + i + 1]
		k := p.nodes[key].src
		if name_is(k, "Type") || name_is(k, "Pages") || name_is(k, "Version") || shadowed(p, d, i) {
			continue
		}
		if j.plan.reordered && name_is(k, "PageLabels") {
			j.warnings += {.Page_Labels}
			continue
		}
		if j.plan.info.clear && name_is(k, "Metadata") {
			continue
		}
		emit_pair(j, c, key, value) or_return
	}
	return nil
}

@(private)
merge_warnings :: proc(j: ^Job) {
	keys := [6]string{"Outlines", "AcroForm", "Names", "Dests", "StructTreeRoot", "PageLabels"}
	for &s in j.e.sources {
		for key in keys {
			if !is_null(&s.pool, dict_find(&s.pool, s.catalog, key)) {
				j.warnings += {.Merge_Data}
				return
			}
		}
	}
}

@(private)
emit_catalog :: proc(j: ^Job) -> Failure {
	src := j.plan.picks[0].source
	s := &j.e.sources[src]
	c := Ctx{src = src, owner = s.catalog_obj, plain = s.catalog_plain}
	puts(&j.out, "<< /Type /Catalog /Pages 2 0 R")
	switch j.plan.mode {
	case .Full:
		catalog_full(j, c) or_return
	case .Subset:
		catalog_subset(j, c) or_return
	case .Merge:
		merge_warnings(j)
	}
	puts(&j.out, " >>")
	return nil
}

// A text value of the Info dictionary: ASCII as an escaped literal, other text
// as UTF-16BE with a byte order mark.
@(private)
emit_text :: proc(j: ^Job, text: string) -> Failure {
	ascii := true
	for i in 0 ..< len(text) {
		if text[i] >= 0x80 {
			ascii = false
			break
		}
	}
	e := j.e
	if ascii {
		if j.encrypting {
			return emit_bytes_string(j, transmute([]u8)text)
		}
		puts(&j.out, "(")
		start := 0
		for i in 0 ..< len(text) {
			escape := ""
			switch text[i] {
			case '(':
				escape = "\\("
			case ')':
				escape = "\\)"
			case '\\':
				escape = "\\\\"
			case '\r':
				escape = "\\r"
			}
			if escape != "" {
				puts(&j.out, text[start:i])
				puts(&j.out, escape)
				start = i + 1
			}
		}
		puts(&j.out, text[start:])
		puts(&j.out, ")")
		return nil
	}
	clear(&e.text_in)
	// Two output bytes per input byte at most, plus the mark.
	if err := reserve(&e.text_in, 2 * len(text) + 2); err != nil {
		return no_memory()
	}
	append(&e.text_in, u8(0xFE), u8(0xFF))
	for r in text {
		units := [2]u16{u16(r), 0}
		count := 1
		if r > 0xFFFF {
			v := u32(r) - 0x10000
			units = {u16(0xD800 + (v >> 10)), u16(0xDC00 + (v & 0x3FF))}
			count = 2
		}
		for unit in units[:count] {
			append(&e.text_in, u8(unit >> 8), u8(unit))
		}
	}
	return emit_bytes_string(j, e.text_in[:])
}

// The Info dictionary of the first source. Returns its number, 0 for none.
@(private)
emit_info :: proc(j: ^Job) -> (num: u32, f: Failure) {
	if j.plan.info.clear {
		return 0, nil
	}
	src := j.plan.picks[0].source
	s := &j.e.sources[src]
	p := &s.pool
	dict := resolve(s, s.info) or_return
	if p.nodes[dict].kind != .Dict {
		dict = NULL_NODE
	}
	editing := false
	for value in j.plan.info.set {
		if _, has := value.?; has {
			editing = true
		}
	}
	if dict == NULL_NODE && !editing {
		return 0, nil
	}
	// Strings in the trailer itself are never encrypted.
	c := Ctx{src = src, plain = true}
	indirect, is_ref := ref_target(s, s.info)
	if is_ref {
		c.owner = indirect
		c.plain = s.objs[indirect].kind == .Member
		if !editing {
			ref_num, res := reference(j, src, s.info, false) or_return
			drain(j) or_return
			return ref_num if res == .Number else 0, nil
		}
	}
	j.next += 1
	num = j.next
	begin_object(j, num, indirect) or_return
	puts(&j.out, "<<")
	d := p.nodes[dict]
	for i := 0; i + 1 < int(d.count); i += 2 {
		key := p.kids[int(d.first) + i]
		value := p.kids[int(d.first) + i + 1]
		replaced := false
		for name in Info_Key {
			if _, has := j.plan.info.set[name].?; has && name_is(p.nodes[key].src, info_name(name)) {
				replaced = true
			}
		}
		if replaced || shadowed(p, d, i) {
			continue
		}
		emit_pair(j, c, key, value) or_return
	}
	for name in Info_Key {
		if text, has := j.plan.info.set[name].?; has {
			puts(&j.out, " /")
			puts(&j.out, info_name(name))
			puts(&j.out, " ")
			emit_text(j, text) or_return
		}
	}
	puts(&j.out, " >>")
	end_object(j) or_return
	drain(j) or_return
	return num, nil
}

@(private)
info_name :: proc "contextless" (key: Info_Key) -> string {
	switch key {
	case .Title:
		return "Title"
	case .Author:
		return "Author"
	case .Subject:
		return "Subject"
	case .Keywords:
		return "Keywords"
	case .Creator:
		return "Creator"
	case .Producer:
		return "Producer"
	}
	return ""
}

@(private)
check_plan :: proc(j: ^Job) -> Failure {
	picks := j.plan.picks
	if len(picks) == 0 {
		return Fault{status = .Usage, code = "no-pages"}
	}
	if len(picks) > MAX_PAGES {
		return limited("pages")
	}
	for pick in picks {
		if int(pick.source) >= len(j.e.sources) || int(pick.page) >= len(j.e.sources[pick.source].pages) {
			return Fault{status = .Usage, code = "page-range"}
		}
		if j.plan.mode != .Merge && pick.source != picks[0].source {
			return internal()
		}
		// The turns that `--degrees` offers.
		switch pick.delta {
		case 0, 90, 180, 270, -90:
		case:
			return Fault{status = .Usage, code = "rotate-delta"}
		}
	}
	// Named destinations of an encrypted source are not decrypted for lookup.
	if j.plan.mode == .Subset && j.e.sources[picks[0].source].cipher.active {
		return unsupported("encrypted-subset")
	}
	return nil
}

@(private)
write_job :: proc(j: ^Job) -> (pages, objects: int, f: Failure) {
	e := j.e
	picks := j.plan.picks
	check_plan(j) or_return
	e.serial += 1
	clear(&e.queue)
	clear(&e.offsets)
	clear(&e.outline)

	// Pages get the numbers 3 onwards before anything can refer to them.
	j.next = 2
	for pick, i in picks {
		obj := e.sources[pick.source].pages[pick.page].obj
		if e.mark[pick.source][obj] == e.serial {
			return 0, 0, Fault{status = .Usage, code = "page-duplicate"}
		}
		j.next += 1
		e.mark[pick.source][obj] = e.serial
		e.number[pick.source][obj] = j.next
		// Page labels follow the sequence, whatever the caller declared.
		if j.plan.mode == .Full {
			j.plan.reordered |= int(pick.page) != i
		}
	}
	// No page is there twice, so a list as long as the source names every page.
	if j.plan.mode == .Full && len(picks) < len(e.sources[picks[0].source].pages) {
		return 0, 0, Fault{status = .Usage, code = "page-coverage"}
	}

	two := j.plan.encrypt != nil && j.plan.encrypt.algorithm == .Aes_256
	for &s in e.sources {
		two ||= s.major >= 2
	}
	puts(&j.out, "%PDF-2.0\n" if two else "%PDF-1.7\n")
	binary := [6]u8{'%', 0xE2, 0xE3, 0xCF, 0xD3, '\n'}
	put(&j.out, binary[:])
	if j.plan.encrypt != nil {
		j.encrypting = true
		setup_crypt(j, j.plan.encrypt) or_return
	}

	if j.plan.mode == .Subset {
		subset_prepare(j, picks[0].source) or_return
	}

	begin_object(j, 1, 0) or_return
	emit_catalog(j) or_return
	end_object(j) or_return
	begin_object(j, 2, 0) or_return
	puts(&j.out, "<< /Type /Pages /Count ")
	put_u64(&j.out, u64(len(picks)))
	puts(&j.out, " /Kids [")
	for i in 0 ..< len(picks) {
		if i > 0 {
			puts(&j.out, " ")
		}
		put_ref(&j.out, u32(3 + i))
	}
	puts(&j.out, "] >>")
	end_object(j) or_return
	for pick, i in picks {
		obj := e.sources[pick.source].pages[pick.page].obj
		begin_object(j, u32(3 + i), obj) or_return
		emit_page(j, pick) or_return
		end_object(j) or_return
	}
	drain(j) or_return
	info := emit_info(j) or_return
	check_shared_arrays(j) or_return
	encrypt_num: u32
	if j.encrypting {
		j.next += 1
		encrypt_num = j.next
		// The dictionary itself is stored plain.
		j.encrypting = false
		begin_object(j, encrypt_num, 0) or_return
		emit_encrypt_dictionary(j)
		end_object(j) or_return
		j.encrypting = true
	}

	xref := u64(len(j.out.buf))
	if j.out.fault != nil {
		return 0, 0, j.out.fault
	}
	digest := sha256_of(j.out.buf[:])
	size := u64(len(e.offsets)) + 1
	puts(&j.out, "xref\n0 ")
	put_u64(&j.out, size)
	puts(&j.out, "\n0000000000 65535 f \n")
	for offset in e.offsets {
		put_offset(&j.out, offset)
		puts(&j.out, " 00000 n \n")
	}
	puts(&j.out, "trailer\n<< /Size ")
	put_u64(&j.out, size)
	puts(&j.out, " /Root 1 0 R")
	if info != 0 {
		puts(&j.out, " /Info ")
		put_ref(&j.out, info)
	}
	first := digest[:16]
	second := digest[:16]
	source := &e.sources[picks[0].source]
	if j.encrypting {
		first, second = j.crypt.id[:], j.crypt.id[:]
	} else if len(source.id) > 0 {
		first = source.id[:]
	}
	puts(&j.out, " /ID [")
	put_hex(&j.out, first)
	put_hex(&j.out, second)
	puts(&j.out, "]")
	if encrypt_num != 0 {
		puts(&j.out, " /Encrypt ")
		put_ref(&j.out, encrypt_num)
	}
	puts(&j.out, " >>\nstartxref\n")
	put_u64(&j.out, xref)
	puts(&j.out, "\n%%EOF\n")
	if j.out.fault != nil {
		return 0, 0, j.out.fault
	}
	if !charge(&e.budget.written, u64(len(j.out.buf)), MAX_TOTAL_BYTES) {
		return 0, 0, limited("total-output")
	}
	return len(picks), len(e.offsets), nil
}

// Builds one output. The caller owns the result only when the failure is nil.
emitter_write :: proc(e: ^Emitter, plan: Plan) -> (Output, Failure) {
	job := Job{e = e, plan = plan}
	limit := e.budget.part_cap
	if limit == 0 || limit > MAX_PART_BYTES {
		limit = MAX_PART_BYTES
	}
	if !builder_init(&job.out, int(limit), e.allocator) {
		return {}, no_memory()
	}
	pages, objects, f := write_job(&job)
	wipe(job.crypt.key[:])
	wipe(job.crypt.object_key[:])
	wipe(e.ivs[:])
	e.iv_at = IV_BLOCK
	if f != nil {
		delete(job.out.buf)
		return {}, f
	}
	return Output{buf = job.out.buf, pages = pages, objects = objects, warnings = job.warnings}, nil
}
