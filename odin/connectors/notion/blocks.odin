// Pure: the blocks of publishPage. The compact argument text is normalized, cut
// to Notion's request limits and rendered without reading a number
// (noko-notion-write.md, section 6). proofs/Publish.lean proves the splitting
// arithmetic.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"

MAX_LIST :: 100 // blocks in one list
MAX_NESTED :: 900 // blocks below the first level of one request
MAX_BYTES :: 399_488 // the block array of one request
MAX_DEPTH :: 3 // levels of blocks in one request
MAX_UNITS :: 2000 // UTF-16 units of one text

@(private)
MAX_ATTACHMENTS :: 1000
@(private)
ZERO_ID :: "00000000-0000-0000-0000-000000000000"
@(private)
UPLOAD_FAILED_TEXT :: "local file upload failed"
@(private)
DISABLED_TEXT :: "local file attachments are disabled"

@(private)
BAD_BLOCK :: "a block must be an object with a type"
@(private)
NO_CONTENT :: "a block has no content under its type"
@(private)
NOT_ARRAYS :: "children and rich_text must be arrays"
@(private)
TWICE :: "a name occurs twice in a block"
@(private)
BAD_LOCAL :: "local_file needs a path and stands in a file block"
@(private)
TOO_MANY_FILES :: "more than 1000 different files"
@(private)
TOO_LARGE_BLOCK :: "a block is larger than Notion accepts"
@(private)
TOO_DEEP :: "a table or columns are nested too deeply"

// Every string and list lives in the allocator that built the tree.
Block :: struct {
	kind:     string, // raw text between the quotes
	// The block is head, rich, tail and the closing braces: {OUTER,"KIND":{INNER.
	// The blocks cut from one input block share head and tail.
	head:     string, // up to the rich text list
	rich:     string, // "rich_text":[...] or empty
	tail:     string, // the members of INNER after it
	bare:     bool, // INNER is empty, so no comma before "children"
	children: []Block, // slice of a finished list; its elements do not move any more
	up:       ^Block, // lifetime: the tree's arena; nil for a root
	index:    int, // place in up.children
	keep:     int, // children sent together with this block
	nested:   int, // blocks below it that are sent with it
	size:     int, // bytes as sent
	id:       Id, // Notion's id once known
}

// The blocks still to append below parent; nil is the page.
Job :: struct {
	parent: ^Block, // lifetime: the tree's arena
	list:   []Block,
}

Attachment :: struct {
	path: string,
	done: bool, // uploaded, id is set
	id:   Id,
	fault: Fault,
}

Tree :: struct {
	roots:       []Block,
	jobs:        [dynamic]Job,
	attachments: [dynamic]Attachment,
}

@(private)
Reading :: struct {
	tree:      ^Tree,
	final:     bool,
	allocator: mem.Allocator,
	local:     int, // blocks read that hold local_file
}

// True when one more block fits a request that has count first-level blocks,
// nested blocks below them and bytes of block array (brackets included).
append_fits :: proc "contextless" (count, nested, bytes, more_nested, more_bytes: int) -> bool {
	limit := MAX_LIST
	when MUTANT == "list_long" {
		limit = MAX_LIST + 1
	}
	return count < limit && nested + more_nested <= MAX_NESTED && bytes + (count > 0 ? 1 : 0) + more_bytes <= MAX_BYTES
}

@(private)
hex4 :: proc "contextless" (s: string) -> int {
	v := 0
	for i in 0 ..< 4 {
		d, ok := hex_value(s[i])
		if !ok {return -1}
		v = v * 16 + d
	}
	return v
}

// The length in bytes of the longest prefix of raw JSON string text (compact's
// spelling) that has at most limit UTF-16 units. An escape is never split, nor
// is a surrogate pair.
cut_units :: proc "contextless" (raw: string, limit: int) -> int {
	i, units := 0, 0
	for i < len(raw) {
		c := raw[i]
		width, unit := 1, 1
		switch {
		case c == '\\' && i + 6 <= len(raw) && raw[i + 1] == 'u':
			width = 6
			v := hex4(raw[i + 2:])
			if v >= 0xd800 && v < 0xdc00 && i + 12 <= len(raw) && raw[i + 6] == '\\' && raw[i + 7] == 'u' {
				low := hex4(raw[i + 8:])
				if low >= 0xdc00 && low < 0xe000 {width, unit = 12, 2}
			}
		case c == '\\':
			width = 2
		case c >= 0xf0:
			width, unit = 4, 2
		case c >= 0xe0:
			width = 3
		case c >= 0xc0:
			width = 2
		}
		if units + unit > limit {return i}
		units += unit
		i += width
	}
	return len(raw)
}

@(private)
refused_children :: proc(detail: string) -> Fault {
	f := bad_argument("children")
	f.detail = detail
	return f
}

// The pieces joined by commas, empty ones left out.
@(private)
joined :: proc(out: ^Sink, parts: []string) {
	written := false
	for p in parts {
		if p == "" {continue}
		if written {put(out, ",")}
		put(out, p)
		written = true
	}
}

// Appends one member `"name":value` to a comma separated list.
@(private)
put_member :: proc(out: ^Sink, name, value: string) {
	if len(out.b.buf) > 0 {put(out, ",")}
	put(out, `"`, name, `":`, value)
}

// Whether used bytes, a comma and more bytes stay within room. It subtracts from
// what is left, so no sum can overflow (proofs/Publish.lean, guard_agrees).
@(private)
part_fits :: proc "contextless" (used, comma, more, room: int) -> bool {
	return used <= room && comma <= room - used && more <= room - used - comma
}

// The bytes of a block without children.
@(private)
bare_bytes :: proc "contextless" (b: ^Block) -> int {
	return len(b.head) + len(b.rich) + len(b.tail) + 2
}

// The parts of one rich text list: every text above MAX_UNITS becomes several
// elements that differ in their content only. room is what one block has left
// for its parts and their commas. A part that does not fit with the others of
// its block is refused before it is built, so that the copies of a large element
// never outgrow what can be sent.
@(private)
rich_parts :: proc(raw: string, room: int, allocator: mem.Allocator) -> ([]string, Fault) {
	used := 0
	admit :: proc(count, size, room: int, used: ^int) -> bool {
		if count % MAX_LIST == 0 {used^ = 0}
		comma := count % MAX_LIST == 0 ? 0 : 1
		if !part_fits(used^, comma, size, room) {return false}
		used^ += comma + size
		return true
	}
	parts := make([dynamic]string, allocator)
	at := 1
	for {
		element, more := elements_next(raw, &at)
		if !more {break}
		content: string
		if strings.has_prefix(element, "{") {
			if text, found := member(element, "text"); found {
				content, _ = member(text, "content")
			}
		}
		if len(content) < 2 || content[0] != '"' || cut_units(content[1:len(content) - 1], MAX_UNITS) == len(content) - 2 {
			if !admit(len(parts), len(element), room, &used) {return nil, refused_children(TOO_LARGE_BLOCK)}
			if _, err := append(&parts, element); err != nil {return nil, fault_of(.Memory)}
			continue
		}
		start := int(uintptr(raw_data(content)) - uintptr(raw_data(element)))
		end := start + len(content)
		rest := content[1:len(content) - 1]
		for len(rest) > 0 {
			n := cut_units(rest, MAX_UNITS)
			if n <= 0 {return nil, refused_children(NOT_ARRAYS)}
			if !admit(len(parts), start + 1 + n + 1 + len(element) - end, room, &used) {
				return nil, refused_children(TOO_LARGE_BLOCK)
			}
			part, err := strings.concatenate({element[:start], `"`, rest[:n], `"`, element[end:]}, allocator)
			if err != nil {return nil, fault_of(.Memory)}
			if _, aerr := append(&parts, part); aerr != nil {return nil, fault_of(.Memory)}
			rest = rest[n:]
		}
	}
	// safety: arena memory, never deleted one by one
	return parts[:], fault_of(.Ok)
}

// The attachment of a local_file object; a new path is added on the first build.
@(private)
attachment_of :: proc(r: ^Reading, value: string) -> (^Attachment, Fault) {
	raw: string
	if strings.has_prefix(value, "{") {raw, _ = member(value, "path")}
	if len(raw) < 3 || raw[0] != '"' {return nil, refused_children(BAD_LOCAL)}
	parsed, err := json.parse(mem.byte_slice(raw_data(raw), len(raw)), .JSON, true, r.allocator)
	if err == .Out_Of_Memory || err == .Invalid_Allocator {return nil, fault_of(.Memory)}
	path, is_string := parsed.(json.String)
	if err != .None || !is_string || path == "" {return nil, refused_children(BAD_LOCAL)}
	for &a in r.tree.attachments {
		if a.path == path {return &a, fault_of(.Ok)}
	}
	// The second build reads the same text, so it finds every path.
	if r.final {return nil, refused_children(BAD_LOCAL)}
	if len(r.tree.attachments) >= MAX_ATTACHMENTS {return nil, refused_children(TOO_MANY_FILES)}
	if _, aerr := append(&r.tree.attachments, Attachment{path = path, fault = fault_of(.Ok)}); aerr != nil {
		return nil, fault_of(.Memory)
	}
	return &r.tree.attachments[len(r.tree.attachments) - 1], fault_of(.Ok)
}

// Appends the block (and the blocks that its long rich text needs) to list.
@(private)
read_block :: proc(r: ^Reading, text: string, list: ^[dynamic]Block) -> Fault {
	if !strings.has_prefix(text, "{") {return refused_children(BAD_BLOCK)}
	allocator := r.allocator
	type_raw, first: string
	types, members := 0, 0
	at := 1
	for {
		name, value, more := members_next(text, &at)
		if !more {break}
		if members == 0 {first = name}
		members += 1
		if name == "type" {
			types += 1
			type_raw = value
		}
	}
	if types > 1 {return refused_children(TWICE)}
	kind: string
	switch {
	case types == 1:
		if len(type_raw) < 2 || type_raw[0] != '"' {return refused_children(BAD_BLOCK)}
		kind = type_raw[1:len(type_raw) - 1]
	case members == 1:
		kind = first
	case:
		return refused_children(BAD_BLOCK)
	}

	outer: Sink
	outer.b.buf.allocator = allocator
	body: string
	bodies := 0
	at = 1
	for {
		name, value, more := members_next(text, &at)
		if !more {break}
		if name == kind {
			bodies += 1
			body = value
			continue
		}
		put_member(&outer, name, value)
	}
	if bodies > 1 {return refused_children(TWICE)}
	if bodies == 0 || !strings.has_prefix(body, "{") {return refused_children(NO_CONTENT)}
	if types == 0 {
		if len(outer.b.buf) > 0 {put(&outer, ",")}
		put(&outer, `"type":"`, kind, `"`)
	}

	// local_file changes which other members stay.
	child_text, rich_text, local_text: string
	child_lists, rich_lists, locals, body_types := 0, 0, 0, 0
	at = 1
	for {
		name, value, more := members_next(body, &at)
		if !more {break}
		switch name {
		case "children":
			child_lists += 1
			child_text = value
		case "rich_text":
			rich_lists += 1
			rich_text = value
		case "local_file":
			locals += 1
			local_text = value
		case "type":
			body_types += 1
		}
	}
	if child_lists > 1 || rich_lists > 1 || locals > 1 || body_types > 1 {return refused_children(TWICE)}
	if child_lists == 1 && !strings.has_prefix(child_text, "[") {return refused_children(NOT_ARRAYS)}
	if rich_lists == 1 && !strings.has_prefix(rich_text, "[") {return refused_children(NOT_ARRAYS)}

	before, after, file_fields: Sink
	before.b.buf.allocator = allocator
	after.b.buf.allocator = allocator
	file_fields.b.buf.allocator = allocator
	seen_rich := false
	at = 1
	for {
		name, value, more := members_next(body, &at)
		if !more {break}
		switch name {
		case "children", "local_file":
			continue
		case "rich_text":
			seen_rich = true
			continue
		case "type", "file_upload":
			if locals == 1 {continue}
		}
		put_member(seen_rich ? &after : &before, name, value)
	}

	replacement := ""
	if locals == 1 {
		a, f := attachment_of(r, local_text)
		if f.status != .Ok {return f}
		r.local += 1
		id := ZERO_ID
		if r.final {
			if a.done {
				id = id_text(&a.id)
			} else {
				replacement = a.fault.status == .Files_Not_Allowed ? DISABLED_TEXT : UPLOAD_FAILED_TEXT
			}
		}
		put(&file_fields, `"type":"file_upload","file_upload":{"id":"`, id, `"}`)
	}

	children: []Block
	if child_lists == 1 {
		found, f := read_list(r, child_text)
		if f.status != .Ok {return f}
		children = found
	}
	if outer.failed || before.failed || after.failed || file_fields.failed {return fault_of(.Memory)}

	if replacement != "" {
		// The whole block, its children included, becomes a text.
		head, err := strings.concatenate({`{"type":"paragraph","paragraph":{"rich_text":[{"text":{"content":"`, replacement, `"},"type":"text"}]`}, allocator)
		if err != nil {return fault_of(.Memory)}
		if _, aerr := append(list, Block{kind = "paragraph", head = head}); aerr != nil {return fault_of(.Memory)}
		return fault_of(.Ok)
	}

	// head and tail are built once and shared by every block of this input block.
	rest: Sink
	rest.b.buf.allocator = allocator
	joined(&rest, {sink_text(&after), sink_text(&file_fields)})
	head: Sink
	head.b.buf.allocator = allocator
	put(&head, "{", sink_text(&outer), `,"`, kind, `":{`, sink_text(&before))
	if rich_lists == 1 && len(before.b.buf) > 0 {put(&head, ",")}
	tail: Sink
	tail.b.buf.allocator = allocator
	if len(rest.b.buf) > 0 && (rich_lists == 1 || len(before.b.buf) > 0) {put(&tail, ",")}
	put(&tail, sink_text(&rest))
	if rest.failed || head.failed || tail.failed {return fault_of(.Memory)}
	bare := rich_lists == 0 && len(before.b.buf) == 0 && len(rest.b.buf) == 0

	parts: []string
	if rich_lists == 1 {
		f: Fault
		around := len(head.b.buf) + len(`"rich_text":[]`) + len(tail.b.buf) + len("}}")
		parts, f = rich_parts(rich_text, MAX_BYTES - len("[]") - around, allocator)
		if f.status != .Ok {return f}
	}
	// One block for each MAX_LIST parts; the children stay with the first.
	blocks := max(1, (len(parts) + MAX_LIST - 1) / MAX_LIST)
	for k in 0 ..< blocks {
		rich: Sink
		rich.b.buf.allocator = allocator
		if rich_lists == 1 {
			put(&rich, `"rich_text":[`)
			joined(&rich, parts[min(k * MAX_LIST, len(parts)):min((k + 1) * MAX_LIST, len(parts))])
			put(&rich, "]")
		}
		if rich.failed {return fault_of(.Memory)}
		block := Block {
			kind = kind,
			head = sink_text(&head),
			rich = sink_text(&rich),
			tail = sink_text(&tail),
			bare = bare,
			children = k == 0 ? children : nil,
		}
		if _, err := append(list, block); err != nil {return fault_of(.Memory)}
	}
	return fault_of(.Ok)
}

@(private)
read_list :: proc(r: ^Reading, array: string) -> ([]Block, Fault) {
	if !strings.has_prefix(array, "[") {return nil, refused_children(NOT_ARRAYS)}
	list := make([dynamic]Block, r.allocator)
	at := 1
	for {
		element, more := elements_next(array, &at)
		if !more {break}
		if f := read_block(r, element, &list); f.status != .Ok {return nil, f}
	}
	// safety: arena memory, never deleted one by one
	return list[:], fault_of(.Ok)
}

// The lists are finished: their elements do not move any more.
@(private)
link :: proc(up: ^Block, list: []Block) {
	for &b, i in list {
		b.up = up
		b.index = i
		link(&b, b.children)
	}
}

// Children that Notion wants at once.
@(private)
least :: proc(kind: string, count: int) -> int {
	switch kind {
	case "table", "column": return min(count, 1)
	case "column_list":     return min(count, 2)
	}
	return 0
}

// Decides how many children go with b. False: b cannot be sent at this place.
@(private)
fit :: proc(b: ^Block, depth, room_nested, room_bytes: int) -> bool {
	b.keep, b.nested, b.size = 0, 0, bare_bytes(b)
	if b.size > room_bytes {return false}
	if depth < MAX_DEPTH && len(b.children) > 0 {
		size := b.size + len(`"children":[]`) + (b.bare ? 0 : 1)
		nested := 0
		for &c, i in b.children {
			if i == MAX_LIST || nested + 1 > room_nested {break}
			comma := i > 0 ? 1 : 0
			if !fit(&c, depth + 1, room_nested - nested - 1, room_bytes - size - comma) {break}
			size += comma + c.size
			nested += 1 + c.nested
			b.keep += 1
		}
		if b.keep > 0 {b.nested, b.size = nested, size}
	}
	return b.keep >= least(b.kind, len(b.children))
}

// A job for b and for every block sent with it that has children left.
@(private)
add_jobs :: proc(t: ^Tree, b: ^Block) -> bool {
	if len(b.children) > b.keep {
		when MUTANT != "rest_lost" {
			if _, err := append(&t.jobs, Job{parent = b, list = b.children[b.keep:]}); err != nil {return false}
		}
	}
	for &c in b.children[:b.keep] {
		if !add_jobs(t, &c) {return false}
	}
	return true
}

// Builds the blocks of the compact array children into t. With final the
// attachments of the first build keep their ids or failures; else they are
// collected anew. All memory comes from allocator, which should be an arena.
tree_build :: proc(t: ^Tree, children: string, final: bool, allocator: mem.Allocator) -> Fault {
	t.roots = nil
	t.jobs = make([dynamic]Job, allocator)
	if !final {t.attachments = make([dynamic]Attachment, allocator)}
	r := Reading{tree = t, final = final, allocator = allocator}
	roots, f := read_list(&r, children)
	if f.status != .Ok {return f}
	// A local_file that no block read stands where Notion has no file.
	if strings.count(children, `"local_file":`) != r.local {return refused_children(BAD_LOCAL)}
	t.roots = roots
	link(nil, roots)
	if len(roots) > 0 {
		if _, err := append(&t.jobs, Job{list = roots}); err != nil {return fault_of(.Memory)}
	}
	for i := 0; i < len(t.jobs); i += 1 {
		list := t.jobs[i].list // the array grows below
		for &b in list {
			if !fit(&b, 1, MAX_NESTED, MAX_BYTES - 2) {
				return refused_children(bare_bytes(&b) > MAX_BYTES - 2 ? TOO_LARGE_BLOCK : TOO_DEEP)
			}
			if !add_jobs(t, &b) {return fault_of(.Memory)}
		}
	}
	return fault_of(.Ok)
}

// How many blocks of list the next request takes. A fitted block always fits
// alone.
take :: proc(list: []Block) -> int {
	count, nested, bytes := 0, 0, 2
	for b in list {
		if !append_fits(count, nested, bytes, b.nested, b.size) {break}
		bytes += b.size + (count > 0 ? 1 : 0)
		nested += b.nested
		count += 1
	}
	return max(count, min(len(list), 1))
}

@(private)
put_block :: proc(out: ^Sink, b: ^Block) {
	put(out, b.head, b.rich, b.tail)
	if b.keep > 0 {
		if !b.bare {put(out, ",")}
		put(out, `"children":[`)
		for &c, i in b.children[:b.keep] {
			if i > 0 {put(out, ",")}
			put_block(out, &c)
		}
		put(out, "]")
	}
	put(out, "}}")
}

// {"children":[...]}
put_append :: proc(out: ^Sink, list: []Block) {
	size := len(`{"children":[]}`)
	for b in list {size += b.size + 1}
	if err := reserve(&out.b.buf, len(out.b.buf) + size); err != nil {
		out.failed = true
		return
	}
	put(out, `{"children":[`)
	for &b, i in list {
		if i > 0 {put(out, ",")}
		put_block(out, &b)
	}
	put(out, "]}")
}
