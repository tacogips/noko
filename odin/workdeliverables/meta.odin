package workdeliverables

// Closed tagged union decoder. The top value holds a kind tag and exactly one
// body under the matching camelCase key. Every level rejects unknown keys.
// Null stands for an absent optional value and never for an empty string.
// Validation of one value yields the canonical bytes that are stored, with
// sorted keys and no nulls, and the checkpoint failure flag. Paths, commands,
// remotes and locators stay inert strings. Nothing here reads a file.

import "core:mem"
import "core:unicode"
import "core:unicode/utf8"

Meta :: struct {
	kind:              Kind,
	checkpoint_failed: bool,
	canonical:         []u8, // owned by the allocator given to meta_decode
}

meta_release :: proc(m: ^Meta, allocator: mem.Allocator) {
	if m.canonical != nil {delete(m.canonical, allocator)}
	m^ = {}
}

@(private)
Spec :: struct {
	name:     string,
	required: bool,
}

// Resolve the members of one object against a closed spec list. out[i] is the
// node of member i or -1 when absent or null. A null required member fails.
@(private)
fields :: proc(d: ^Doc, n: int, specs: []Spec, out: []int) -> Reason {
	if d.nodes[n].kind != .Object {return .Invalid}
	for i in 0 ..< len(specs) {out[i] = -1}
	for k := 0; k < d.nodes[n].count; k += 2 {
		key := node_str(d, child(d, n, k))
		found := false
		for s, i in specs {
			if s.name != key {continue}
			found = true
			v := child(d, n, k + 1)
			if d.nodes[v].kind == .Null {
				if s.required {return .Invalid}
			} else {
				out[i] = v
			}
		}
		if !found {return .Invalid}
	}
	for s, i in specs {
		if s.required && out[i] < 0 {return .Invalid}
	}
	return .None
}

@(private)
nonblank :: proc(d: ^Doc, i: int) -> bool {
	if i < 0 || d.nodes[i].kind != .String {return false}
	for r in node_str(d, i) {
		if !unicode.is_white_space(r) {return true}
	}
	return false
}

@(private)
opt_nonblank :: proc(d: ^Doc, i: int) -> bool {
	return i < 0 || nonblank(d, i)
}

// Empty historical lists stay valid. Every member must be a nonblank string.
@(private)
string_list :: proc(d: ^Doc, i: int) -> bool {
	if i < 0 || d.nodes[i].kind != .Array {return false}
	for k in 0 ..< d.nodes[i].count {
		if !nonblank(d, child(d, i, k)) {return false}
	}
	return true
}

@(private)
hex64_lower :: proc(s: string) -> bool {
	if len(s) != 64 {return false}
	for c in transmute([]u8)s {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}

@(private)
digits :: proc(s: string, at, n: int) -> (v: int, ok: bool) {
	if at + n > len(s) {return 0, false}
	for i in 0 ..< n {
		c := s[at + i]
		if c < '0' || c > '9' {return 0, false}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

// RFC 3339 date and time with a mandatory Z or numeric offset.
timestamp_ok :: proc(s: string) -> bool {
	if len(s) < 20 {return false}
	year, ok1 := digits(s, 0, 4)
	month, ok2 := digits(s, 5, 2)
	day, ok3 := digits(s, 8, 2)
	hour, ok4 := digits(s, 11, 2)
	minute, ok5 := digits(s, 14, 2)
	second, ok6 := digits(s, 17, 2)
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) {return false}
	if s[4] != '-' || s[7] != '-' || (s[10] != 'T' && s[10] != 't') || s[13] != ':' || s[16] != ':' {return false}
	if month < 1 || month > 12 || hour > 23 || minute > 59 || second > 59 {return false}
	dim := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	leap := year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
	limit := dim[month - 1]
	if month == 2 && leap {limit = 29}
	if day < 1 || day > limit {return false}
	at := 19
	if s[at] == '.' {
		at += 1
		start := at
		for at < len(s) && s[at] >= '0' && s[at] <= '9' {at += 1}
		if at == start {return false}
	}
	if at >= len(s) {return false}
	if s[at] == 'Z' || s[at] == 'z' {return at + 1 == len(s)}
	if s[at] != '+' && s[at] != '-' {return false}
	if at + 6 != len(s) || s[at + 3] != ':' {return false}
	oh, ok7 := digits(s, at + 1, 2)
	om, ok8 := digits(s, at + 4, 2)
	return ok7 && ok8 && oh <= 23 && om <= 59
}

@(private)
repository_state :: proc(d: ^Doc, n: int) -> (failed: bool, why: Reason) {
	specs := [3]Spec{{"kind", true}, {"reason", false}, {"lastKnown", false}}
	f: [3]int
	if why = fields(d, n, specs[:], f[:]); why != .None {return}
	if !nonblank(d, f[0]) {return false, .Invalid}
	switch node_str(d, f[0]) {
	case "published":
		if f[1] >= 0 || f[2] >= 0 {return false, .Invalid}
	case "checkpointFailed":
		if !nonblank(d, f[1]) || f[2] >= 0 {return false, .Invalid}
		return true, .None
	case "unpublished":
		if f[1] >= 0 || !opt_nonblank(d, f[2]) {return false, .Invalid}
	case: return false, .Invalid
	}
	return false, .None
}

@(private)
validate_repository :: proc(d: ^Doc, n: int) -> (failed: bool, why: Reason) {
	specs := [7]Spec{{"root", true}, {"remote", true}, {"branch", true}, {"baseRevision", true}, {"dirtyPaths", true}, {"state", true}, {"headCommit", false}}
	f: [7]int
	if why = fields(d, n, specs[:], f[:]); why != .None {return}
	for i in 0 ..< 4 {
		if !nonblank(d, f[i]) {return false, .Invalid}
	}
	if !string_list(d, f[4]) || !opt_nonblank(d, f[6]) {return false, .Invalid}
	return repository_state(d, f[5])
}

@(private)
validate_document :: proc(d: ^Doc, n: int) -> Reason {
	specs := [4]Spec{{"store", true}, {"ids", true}, {"producedByStepIds", true}, {"instance", false}}
	f: [4]int
	if why := fields(d, n, specs[:], f[:]); why != .None {return why}
	if !nonblank(d, f[0]) || !string_list(d, f[1]) || !string_list(d, f[2]) || !opt_nonblank(d, f[3]) {return .Invalid}
	return .None
}

@(private)
validate_bundle :: proc(d: ^Doc, n: int) -> Reason {
	specs := [2]Spec{{"files", true}, {"location", true}}
	f: [2]int
	if why := fields(d, n, specs[:], f[:]); why != .None {return why}
	files := f[0]
	if d.nodes[files].kind != .Array {return .Invalid}
	if d.nodes[files].count > MAX_FILES {return .Limit}
	remaining: u64 = MAX_BUNDLE_BYTES
	for k in 0 ..< d.nodes[files].count {
		fs := [3]Spec{{"path", true}, {"sha256", true}, {"bytes", true}}
		ff: [3]int
		if why := fields(d, child(d, files, k), fs[:], ff[:]); why != .None {return why}
		if !nonblank(d, ff[0]) || d.nodes[ff[1]].kind != .String || !hex64_lower(node_str(d, ff[1])) || d.nodes[ff[2]].kind != .Number {return .Invalid}
		size := d.nodes[ff[2]].num
		if size > remaining {return .Limit}
		remaining -= size
	}
	ls := [4]Spec{{"kind", true}, {"locator", true}, {"digest", true}, {"writtenAt", true}}
	lf: [4]int
	if why := fields(d, f[1], ls[:], lf[:]); why != .None {return why}
	if d.nodes[lf[0]].kind != .String {return .Invalid}
	switch node_str(d, lf[0]) {
	case "store", "gitRef", "file", "command":
	case: return .Invalid
	}
	if !nonblank(d, lf[1]) || !nonblank(d, lf[2]) {return .Invalid}
	if d.nodes[lf[3]].kind != .String || !timestamp_ok(node_str(d, lf[3])) {return .Invalid}
	return .None
}

@(private)
validate_local_only :: proc(d: ^Doc, n: int) -> Reason {
	specs := [3]Spec{{"kind", true}, {"path", true}, {"bytes", false}}
	f: [3]int
	if why := fields(d, n, specs[:], f[:]); why != .None {return why}
	if !nonblank(d, f[0]) || !nonblank(d, f[1]) {return .Invalid}
	if f[2] >= 0 && d.nodes[f[2]].kind != .Number {return .Invalid}
	return .None
}

@(private)
Top_Body :: [4]string{"repository", "document", "artifactBundle", "localOnly"}

// Validate the whole tree and report the kind and the checkpoint flag.
@(private)
validate_tree :: proc(d: ^Doc, root: int) -> (kind: Kind, failed: bool, why: Reason) {
	bodies := Top_Body
	specs := [5]Spec{{"kind", true}, {bodies[0], false}, {bodies[1], false}, {bodies[2], false}, {bodies[3], false}}
	f: [5]int
	if why = fields(d, root, specs[:], f[:]); why != .None {return}
	if d.nodes[f[0]].kind != .String {return .Repository, false, .Invalid}
	k, kok := kind_parse(node_str(d, f[0]))
	if !kok {return .Repository, false, .Invalid}
	for i in 1 ..= 4 {
		if (i == int(k)) != (f[i] >= 0) {return k, false, .Invalid}
	}
	body := f[int(k)]
	switch k {
	case .Repository: failed, why = validate_repository(d, body)
	case .Document: why = validate_document(d, body)
	case .Artifact_Bundle: why = validate_bundle(d, body)
	case .Local_Only: why = validate_local_only(d, body)
	}
	return k, failed, why
}

// Append bytes, reporting allocation failure as false (append returns an
// Allocator_Error, which or_return cannot propagate from a bool proc).
@(private)
put :: proc(out: ^[dynamic]u8, vs: ..u8) -> bool {
	_, err := append(out, ..vs)
	return err == nil
}

@(private)
emit_string :: proc(out: ^[dynamic]u8, s: string) -> bool {
	hex := "0123456789abcdef"
	put(out, '"') or_return
	for c in transmute([]u8)s {
		switch {
		case c == '"': put(out, '\\', '"') or_return
		case c == '\\': put(out, '\\', '\\') or_return
		case c < 0x20: put(out, '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]) or_return
		case: put(out, c) or_return
		}
	}
	put(out, '"') or_return
	return true
}

@(private)
emit_u64 :: proc(out: ^[dynamic]u8, v: u64) -> bool {
	buf: [20]u8
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	put(out, ..buf[i:]) or_return
	return true
}

// Sorted keys, no nulls, arrays in order, compact. Idempotent.
@(private)
emit_node :: proc(d: ^Doc, i: int, out: ^[dynamic]u8) -> bool {
	n := d.nodes[i]
	switch n.kind {
	case .Null: put(out, 'n', 'u', 'l', 'l') or_return
	case .Number: emit_u64(out, n.num) or_return
	case .String: emit_string(out, node_str(d, i)) or_return
	case .Array:
		put(out, '[') or_return
		for k in 0 ..< n.count {
			if k > 0 {put(out, ',') or_return}
			emit_node(d, child(d, i, k), out) or_return
		}
		put(out, ']') or_return
	case .Object:
		order: [MAX_ENTRIES]int
		m := 0
		for k := 0; k < n.count; k += 2 {
			if d.nodes[child(d, i, k + 1)].kind == .Null {continue}
			at := m
			for at > 0 && node_str(d, child(d, i, order[at - 1])) > node_str(d, child(d, i, k)) {
				order[at] = order[at - 1]
				at -= 1
			}
			order[at] = k
			m += 1
		}
		put(out, '{') or_return
		for j in 0 ..< m {
			if j > 0 {put(out, ',') or_return}
			emit_string(out, node_str(d, child(d, i, order[j]))) or_return
			put(out, ':') or_return
			emit_node(d, child(d, i, order[j] + 1), out) or_return
		}
		put(out, '}') or_return
	}
	return true
}

// Decode and validate one typed value. The canonical bytes are copied with the
// given allocator. Nothing is retained on failure.
meta_decode :: proc(data: []u8, allocator: mem.Allocator) -> (m: Meta, why: Reason) {
	if len(data) > MAX_META {return {}, .Limit}
	doc, root, perr := json_parse(data, MAX_META, allocator)
	if perr != .None {return {}, perr}
	defer doc_release(&doc)
	kind, failed, verr := validate_tree(&doc, root)
	if verr != .None {return {}, verr}
	out := make([dynamic]u8, 0, len(data) + 16, allocator)
	if !emit_node(&doc, root, &out) {
		delete(out)
		return {}, .Out_Of_Memory
	}
	if len(out) > MAX_META {
		delete(out)
		return {}, .Limit
	}
	return Meta{kind = kind, checkpoint_failed = failed, canonical = out[:]}, .None
}

// Validate every element, then return the OR of the checkpoint failures. A
// failure flag only describes the input and grants no right.
validate_all :: proc(items: [][]u8, allocator: mem.Allocator) -> (any_failed: bool, why: Reason) {
	if len(items) > MAX_ENTRIES {return false, .Limit}
	first := Reason.None
	for item in items {
		m, w := meta_decode(item, allocator)
		if w != .None {
			if first == .None {first = w}
			continue
		}
		any_failed ||= m.checkpoint_failed
		meta_release(&m, allocator)
	}
	if first != .None {return false, first}
	return any_failed, .None
}

// Retained for the UTF-8 check of operator-supplied text.
text_clean :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}
