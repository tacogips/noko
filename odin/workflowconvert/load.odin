package workflowconvert

// Reading, the id and path rules, payloads and tree helpers.

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import cli "../workflowcli"

@(private)
Node :: cli.Node

// One file-backed node payload of one layer. code is None unless a file failed
// to load: it is reported only when a reachable step uses the node.
@(private)
Payload :: struct {
	node:                  string,
	tree:                  Node,
	has_tree:              bool,
	code:                  Code,
	field, detail:         string,
	// Built by the first prompt that names one, after inheritance and patches.
	// Loaded payloads never build it, so resolved copies do not share it.
	variables:             Variables,
}

@(private)
Loaded :: struct {
	root:     Node,
	id:       string, // "" when unknown
	usable:   bool,
	payloads: [dynamic]Payload,
	findings: [dynamic]Finding, // refusals of an unusable source
}

@(private)
State :: struct {
	sources:    []Source,
	files:      Files,
	// The result arena, or the memory of the current workflow while it is judged.
	a:          mem.Allocator,
	watched:    ^Watched,
	backing:    mem.Allocator, // the scratch of convert
	loaded:     []Loaded,
	read_files: int,
	read_bytes: int,
	exhausted:  bool, // a read passed what was left of read_bytes
	scanned:    int,  // bytes searched for replacements, over the whole call
	replaced:   int,  // bytes of replaced strings in the current workflow
	// A search of the current workflow was refused for MAX_SCANNED.
	scan_refused: bool,
	stats:      Stats,
}

// Work actually done, read by tests.
@(private)
Stats :: struct {
	index_builds, index_inserts: int,
	classified, digits:          int,
	step_requests:               int, // backing requests for the memory of single steps
}

// The member of an object, or nil. The pointer lives until the object grows.
@(private)
member :: proc(object: Node, key: string) -> ^Node {
	if object.kind != .Object {
		return nil
	}
	for &child in object.children {
		if child.key == key {
			return &child
		}
	}
	return nil
}

// null, false, "", [] and {} count as absent.
@(private)
is_absent :: proc(node: Node) -> bool {
	switch node.kind {
	case .Scalar:
		return node.text == "null" || node.text == "false"
	case .String:
		return node.text == ""
	case .Array, .Object:
		return len(node.children) == 0
	}
	return false
}

@(private)
present :: proc(object: Node, key: string) -> ^Node {
	found := member(object, key)
	if found == nil || is_absent(found^) {
		return nil
	}
	return found
}

// The string value of a present member, else "".
@(private)
string_of :: proc(object: Node, key: string) -> string {
	found := present(object, key)
	if found == nil || found.kind != .String {
		return ""
	}
	return found.text
}

// Deep copy of the arrays. Keys and texts are immutable and shared.
@(private)
copy_tree :: proc(node: Node, a: mem.Allocator) -> Node {
	result := node
	if node.kind != .Array && node.kind != .Object {
		return result
	}
	result.children = make([dynamic]Node, 0, len(node.children), a)
	for child in node.children {
		append(&result.children, copy_tree(child, a))
	}
	return result
}

@(private)
set_member :: proc(object: ^Node, key: string, value: Node) {
	replacement := value
	replacement.key = key
	for &child in object.children {
		if child.key == key {
			child = replacement
			return
		}
	}
	append(&object.children, replacement)
}

@(private)
remove_member :: proc(object: ^Node, key: string) {
	for i := len(object.children) - 1; i >= 0; i -= 1 {
		if object.children[i].key == key {
			ordered_remove(&object.children, i)
		}
	}
}

@(private)
text_node :: proc(value: string) -> Node {
	return {kind = .String, text = value}
}

@(private)
join :: proc(a: mem.Allocator, parts: ..string) -> string {
	return strings.concatenate(parts, a)
}

// An authored id can be as long as its document, and its location is repeated
// by every finding about it. A longer one than a valid id is shown as a prefix
// of at most MAX_LOCATION_ID bytes, cut at a rune boundary, and 128 bits of the
// SHA-256 of the whole id, which tells apart ids that share the prefix.
@(private)
MAX_LOCATION_ID :: 128

// "node " or "step " and the id. Ids of at most MAX_LOCATION_ID bytes keep
// their bytes; the compact form is always longer than that, so it cannot equal
// a short one.
@(private)
location :: proc(a: mem.Allocator, kind, id: string) -> string {
	if len(id) <= MAX_LOCATION_ID {
		return join(a, kind, id)
	}
	end := MAX_LOCATION_ID
	for end > 0 && !utf8.rune_start(id[end]) {
		end -= 1
	}
	digest: [sha2.DIGEST_SIZE_256]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)id)
	sha2.final(&ctx, digest[:])
	hex := "0123456789abcdef"
	shown: [32]u8
	for i in 0 ..< 16 {
		shown[2 * i], shown[2 * i + 1] = hex[digest[i] >> 4], hex[digest[i] & 15]
	}
	return join(a, kind, id[:end], "…[", string(shown[:]), "]")
}

// The id rule of flowplan.valid_id, which is private there.
@(private)
valid_id :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > 128 {
		return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {
			continue
		}
		if i == 0 || (c != '.' && c != '-' && c != '_') || (c == '.' && name[i - 1] == '.') {
			return false
		}
	}
	return true
}

// A relative path inside a bundle. One leading "./" is removed.
@(private)
clean_path :: proc(raw: string) -> (string, bool) {
	if len(raw) == 0 || len(raw) > 4096 || raw[0] == '/' {
		return "", false
	}
	if strings.index_byte(raw, 0) >= 0 || strings.index_byte(raw, '\\') >= 0 {
		return "", false
	}
	path := strings.trim_prefix(raw, "./")
	rest := path
	parts := 0
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." {
			return "", false
		}
		parts += 1
	}
	// split_iterator does not yield a final empty part.
	if parts == 0 || path[len(path) - 1] == '/' {
		return "", false
	}
	return path, true
}

// A file over what was left of the call's bytes ends all reading: each further
// one would be read from disk only to be refused.
@(private)
over_allowance :: proc "contextless" (s: ^State, allowance: int) -> Code {
	s.exhausted = allowance < MAX_FILE_BYTES
	return .Too_Large
}

// Every read goes through here: it counts files and bytes.
@(private)
read_file :: proc(s: ^State, source: int, path: string) -> (bytes: []u8, code: Code) {
	// With no byte left the host is not asked: it reads before it compares.
	if s.read_files >= MAX_READ_FILES || s.exhausted || s.read_bytes >= MAX_READ_BYTES {
		return nil, .Too_Large
	}
	s.read_files += 1
	// The host checks this before it copies, so no over-budget byte is kept.
	allowance := min(MAX_FILE_BYTES, MAX_READ_BYTES - s.read_bytes)
	data, status := s.files.read(s.files.data, source, path, allowance, s.a)
	switch status {
	case .Ok:
	case .Unreadable:
		return nil, .File_Unreadable
	case .Out_Of_Memory:
		s.watched.failed = true
		return nil, .File_Unreadable
	case .Too_Large:
		return nil, over_allowance(s, allowance)
	}
	if len(data) > allowance {
		return nil, over_allowance(s, allowance)
	}
	s.read_bytes += len(data)
	return data, .None
}

@(private)
FILE_KEYS := [3]struct {
	file, base: string,
}{
	{"promptTemplateFile", "promptTemplate"},
	{"systemPromptTemplateFile", "systemPromptTemplate"},
	{"sessionStartPromptTemplateFile", "sessionStartPromptTemplate"},
}

@(private)
read_json_object :: proc(s: ^State, source: int, path: string) -> (tree: Node, code: Code) {
	bytes, read := read_file(s, source, path)
	if read != .None {
		return {}, read
	}
	root, ok := cli.read_document(string(bytes), s.a)
	if !ok {
		return {}, .Invalid_Json
	}
	if root.kind != .Object {
		return {}, .Invalid_Field
	}
	return root, .None
}

@(private)
load_payload :: proc(s: ^State, source: int, node: string, file: Node) -> (payload: Payload) {
	payload.node = node
	if file.kind != .String {
		payload.code, payload.field = .Invalid_Field, "nodeFile"
		return
	}
	if !s.sources[source].bundle {
		payload.code, payload.field, payload.detail = .File_Unreadable, "nodeFile", "pass the folder"
		return
	}
	path, ok := clean_path(file.text)
	if !ok {
		payload.code, payload.field = .File_Unreadable, "nodeFile"
		return
	}
	if cli.import_name(path) == .Unsupported {
		payload.code, payload.field = .Yaml_Or_Toml, "nodeFile"
		return
	}
	tree, code := read_json_object(s, source, path)
	if code != .None {
		payload.code, payload.field = code, "nodeFile"
		return
	}
	payload.tree, payload.has_tree = tree, true
	if inner := present(tree, "id"); inner != nil {
		if inner.kind != .String || inner.text != node {
			payload.code, payload.field = .Invalid_Field, "id"
			return
		}
	}
	for keys in FILE_KEYS {
		named := present(payload.tree, keys.file)
		if named == nil {
			continue
		}
		if named.kind != .String {
			payload.code, payload.field = .Invalid_Field, keys.file
			return
		}
		relative, valid := clean_path(named.text)
		if !valid {
			payload.code, payload.field = .File_Unreadable, keys.file
			return
		}
		bytes, read := read_file(s, source, relative)
		if read != .None {
			payload.code, payload.field = read, keys.file
			return
		}
		text := string(bytes)
		if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {
			payload.code, payload.field = .Prompt_Not_Text, keys.file
			return
		}
		set_member(&payload.tree, keys.base, text_node(text))
	}
	return
}

@(private)
refuse_load :: proc(l: ^Loaded, code: Code, field: string, detail := "") {
	append(&l.findings, Finding{code, "document", field, detail})
}

@(private)
load_source :: proc(s: ^State, index: int) -> (l: Loaded) {
	l.payloads = make([dynamic]Payload, s.a)
	l.findings = make([dynamic]Finding, s.a)
	if s.sources[index].unsupported {
		refuse_load(&l, .Yaml_Or_Toml, "")
		return
	}
	root, code := read_json_object(s, index, "")
	// The definition itself is not an object: not a JSON workflow.
	if code == .Invalid_Field {
		code = .Invalid_Json
	}
	if code != .None {
		refuse_load(&l, code, "")
		return
	}
	l.root = root
	id := present(root, "id")
	workflow := present(root, "workflowId")
	chosen := id if id != nil else workflow
	if chosen == nil {
		refuse_load(&l, .Invalid_Field, "workflowId", "missing")
		return
	}
	differ := id != nil && workflow != nil && (workflow.kind != .String || id.text != workflow.text)
	if chosen.kind != .String || !valid_id(chosen.text) || differ {
		refuse_load(&l, .Invalid_Field, "workflowId")
		return
	}
	l.id, l.usable = chosen.text, true
	// A list this long is refused before any payload is used, so none is read.
	// Its entries are still known to a patch that names them.
	oversized := len(array_of(root, "nodes")) + len(array_of(root, "nodeRegistry")) > MAX_NODES
	for section in ([2]string{"nodes", "nodeRegistry"}) {
		entries := present(root, section)
		if entries == nil || entries.kind != .Array {
			continue
		}
		for entry in entries.children {
			node := string_of(entry, "id")
			file := present(entry, "nodeFile")
			if node == "" || file == nil {
				continue
			}
			if oversized {
				append(&l.payloads, Payload{node = node, code = .Too_Large, field = "nodeFile"})
				continue
			}
			append(&l.payloads, load_payload(s, index, node, file^))
		}
	}
	return
}
