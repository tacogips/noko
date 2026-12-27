package flowplan

import "core:mem"
import "core:strings"

MAX_OBSERVATION_INLINE_LIMIT :: 10000
DEFAULT_OBSERVATION_INLINE_LIMIT :: 1

Workspace_Identity :: struct {device, inode: u64}

// paths_from borrows the compiled plan.
Change_Tracking :: struct {
	paths_from: string,
	root_identity: Workspace_Identity,
	observation_inline_limit: u32,
}

Change_Binding :: struct {source, worker: Step_Index, edge: Edge_Index}

@(private)
canonical_decimal :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || len(text) > 1 && text[0] == '0' {return 0, false}
	n: u64
	for i in 0 ..< len(text) {
		b := text[i]
		if b < '0' || b > '9' {return 0, false}
		digit := u64(b - '0')
		if n > (max(u64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

@(private)
workspace_identity :: proc(text: string) -> (Workspace_Identity, bool) {
	at := strings.index_byte(text, ':')
	if at < 0 {return {}, false}
	device, device_ok := canonical_decimal(text[:at])
	inode, inode_ok := canonical_decimal(text[at+1:])
	if !device_ok || !inode_ok || inode == 0 {return {}, false}
	return {device, inode}, true
}

@(private)
schema_change_tracking :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	if !fields(s,i,{"pathsFrom","rootIdentity","observationInlineLimit"},2,&f) {return false}
	paths, root, inline := f.values[0], f.values[1], f.values[2]
	if s.tape[paths].kind != .Text {return reject(s,paths,.Wrong_Type)}
	if !valid_items_pointer(decoded(s,paths)) {return reject(s,paths,.Invalid_Value)}
	if s.tape[root].kind != .Text {return reject(s,root,.Wrong_Type)}
	if _, ok := workspace_identity(decoded(s,root)); !ok {return reject(s,root,.Invalid_Value)}
	if inline == 0 {return true}
	t := s.tape[inline]
	if t.kind != .Number {return reject(s,inline,.Wrong_Type)}
	n, ok := canonical_decimal(string(s.source[t.start:t.end]))
	return ok && n <= MAX_OBSERVATION_INLINE_LIMIT || reject(s,inline,.Invalid_Value)
}

@(private)
lower_change_tracking :: proc(s: ^Schema, record: ^Command_Record, i: u32) {
	record.tracking = true
	record.paths_from = token_span(s.tape[lookup_member(s,i,"pathsFrom")])
	record.root_identity, _ = workspace_identity(decoded(s,lookup_member(s,i,"rootIdentity")))
	record.observation_inline_limit = DEFAULT_OBSERVATION_INLINE_LIMIT
	if limit := lookup_member(s,i,"observationInlineLimit"); limit != 0 {
		record.observation_inline_limit = validated_uint(s,limit)
	}
}

command_change_tracking :: proc(p: ^Plan, node: Node_Index) -> (Change_Tracking, bool) {
	b, r := command_record(p,node)
	if r == nil || !r.tracking {return {}, false}
	return {material(b.pool,r.paths_from), r.root_identity, r.observation_inline_limit}, true
}

// Authorize the shape against the resolved graph. The caller still checks the
// effective command grant and filesystem identity before using the binding.
command_change_binding :: proc(p: ^Plan, node: Node_Index) -> (Change_Binding, bool) {
	b, r := command_record(p,node)
	if r == nil || !r.tracking {return {}, false}
	g := &b.graph
	worker := -1
	for step, i in g.steps[:g.n_steps] {
		if step.node != node {continue}
		if worker >= 0 || step.role != .Worker || Step_Index(i) == g.entry {return {}, false}
		worker = i
	}
	if worker < 0 {return {}, false}
	result: Change_Binding
	found := false
	for e, i in g.edges[:g.n_edges] {
		route := g.steps[e.source].route
		if e.source == Step_Index(worker) || route == .Fanout && e.join == Step_Index(worker) {return {}, false}
		if e.destination != Step_Index(worker) {continue}
		if found || route != .Fanout || !e.dynamic_items || e.ownership != .Shared_Workspace ||
			e.source == e.join || e.source != g.steps[worker].owner {return {}, false}
		result = {e.source, e.destination, Edge_Index(i)}
		found = true
	}
	return result, found
}

// Resolves a pointer on an already scanned token tape. Duplicate decoded
// matches at any traversed object make the selection ambiguous.
@(private)
change_pointer :: proc(s: ^Schema, pointer: string) -> (u32, bool) {
	if !valid_items_pointer(pointer) {return 0, false}
	at: u32
	rest := pointer
	for len(rest) != 0 {
		end := strings.index_byte(rest[1:], '/')
		end = len(rest) if end < 0 else end + 1
		part := rest[1:end]
		rest = rest[end:]
		buf: [MAX_ITEMS_POINTER]u8
		n := 0
		for i := 0; i < len(part); i += 1 {
			b := part[i]
			if b == '~' {
				i += 1
				b = '~' if part[i] == '0' else '/'
			}
			buf[n] = b
			n += 1
		}
		name := string(buf[:n])
		#partial switch s.tape[at].kind {
		case .Object:
			found: u32
			for k := at+1; k < s.tape[at].next; k = s.tape[k+1].next {
				if decoded(s,k) != name {continue}
				if found != 0 {return 0, false}
				found = k+1
			}
			if found == 0 {return 0, false}
			at = found
		case .Array:
			index, ok := canonical_decimal(name)
			if !ok {return 0, false}
			k := at+1
			for k < s.tape[at].next && index > 0 {
				k = s.tape[k].next
				index -= 1
			}
			if k == s.tape[at].next {return 0, false}
			at = k
		case:
			return 0, false
		}
	}
	return at, true
}

MAX_CHANGE_PATHS_PER_ITEM :: 32

// Parses one raw item, before the scheduler's string decoding. Results borrow
// the supplied exact-capacity output buffer until the caller consumes them.
change_item_paths :: proc(raw: []u8, pointer: string, out: []u8, paths: ^[MAX_CHANGE_PATHS_PER_ITEM]string) -> (int, int, bool) {
	// A validated scheduler item has at most MAX_COMMAND_TEXT minified
	// bytes, which bounds both the token count and the decoded pool.
	tape: [MAX_COMMAND_TEXT]Token
	pool: [MAX_COMMAND_TEXT]u8
	parsed := scan(raw,pool[:],tape[:])
	if parsed.code != .None {return 0,0,false}
	s := Schema{pool = pool[:parsed.used], tape = tape[:parsed.count]}
	at, found := change_pointer(&s,pointer)
	if !found || s.tape[at].kind != .Array {return 0,0,false}
	n, used := 0, 0
	for k := at+1; k < s.tape[at].next; k = s.tape[k].next {
		if s.tape[k].kind != .Text || n == len(paths) {return 0,0,false}
		path := decoded(&s,k)
		if len(path) > len(out)-used || !change_relative_path(path) {return 0,0,false}
		at_path := n
		for at_path > 0 && paths[at_path-1] > path {at_path -= 1}
		if at_path > 0 && paths[at_path-1] == path {return 0,0,false}
		copy(out[used:],path)
		for j := n; j > at_path; j -= 1 {paths[j] = paths[j-1]}
		paths[at_path] = string(out[used:][:len(path)])
		used += len(path)
		n += 1
	}
	// Search all component prefixes. An unrelated intervening path can sort
	// ahead of a descendant, so adjacency alone is insufficient.
	for i in 0 ..< n {
		for j in i+1 ..< n {
			if strings.has_prefix(paths[j],paths[i]) && len(paths[j]) > len(paths[i]) &&
				paths[j][len(paths[i])] == '/' {return 0,0,false}
		}
	}
	return n, used, n > 0
}

// The scanner validates UTF-8 for declarations; callers using directory
// entries must also validate their UTF-8.
change_relative_path :: proc(path: string) -> bool {
	if len(path) > MAX_COMMAND_PATH || !clean_components(path) || strings.index_byte(path,'\\') >= 0 {
		return false
	}
	components := 1
	for i in 0 ..< len(path) {
		if path[i] == '/' {components += 1}
	}
	return components <= 16
}

// Check the whole source pointer for duplicate decoded matches before the
// scheduler's items_find is used for the raw spans.
change_source_pointer :: proc(source: []u8, pointer: string, a: mem.Allocator) -> bool {
	MAX_SOURCE :: 65536
	if len(source) == 0 || len(source) > MAX_SOURCE {return false}
	if pointer == "" {return true} // items_find validates the root array.
	tape, tape_err := make([]Token,len(source),a)
	if tape_err != nil {return false}
	defer delete(tape,a)
	pool,pool_err := make([]u8,len(source),a)
	if pool_err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(pool),len(pool))
		delete(pool,a)
	}
	parsed := scan(source,pool,tape)
	if parsed.code != .None {return false}
	s := Schema{pool = pool[:parsed.used], tape = tape[:parsed.count]}
	at, found := change_pointer(&s,pointer)
	return found && s.tape[at].kind == .Array
}
