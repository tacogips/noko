package servicemanifest

import catalog "../connectors/catalog"
import "core:slice"
import "core:strings"

// Compile the connector table and the external graph into one owned snapshot. Nothing
// is returned on failure and every partial allocation is released. The result borrows
// nothing from the input.
compile :: proc(input: Input, allocator := context.allocator) -> (c: Catalog, err: Error) {
	c.alloc = allocator
	err = build(&c, input)
	if err != .None {
		close(&c)
		return {}, err
	}
	return c, .None
}

@(private)
build :: proc(c: ^Catalog, in_: Input) -> Error {
	if err := check_budgets(in_); err != .None {return err}
	// Identities and roots.
	for s, i in in_.sources {
		if len(s.key) == 0 || len(s.id) == 0 || len(s.version) == 0 {return .Bad_Input}
		for j in 0 ..< i {
			if in_.sources[j].key == s.key {return .Duplicate_Key}
		}
	}
	// The fixed built-in catalog has no sources and no roots. Any other input names both.
	builtin_only := len(in_.sources) == 0 && len(in_.package_root) == 0 && len(in_.local_root) == 0
	pkg_root, loc_root := -1, -1
	walk: Walk
	walk.sources = in_.sources
	if !builtin_only {
		pkg_root = index_of(in_.sources, in_.package_root)
		loc_root = index_of(in_.sources, in_.local_root)
		if pkg_root < 0 || loc_root < 0 {return .Missing_Edge}
		if in_.sources[pkg_root].kind != .Package || in_.sources[loc_root].kind != .Local {return .Foreign_Origin}

		// Walk both parents. A shared child is visited once and both edges stay.
		for r in ([2]int{pkg_root, loc_root}) {
			walk.root_kind = in_.sources[r].kind
			if err := visit(&walk, r, 0); err != .None {return err}
		}
		for i in 0 ..< len(in_.sources) {
			if walk.state[i] != 2 {return .Unreachable}
		}
	}

	// Host pins for package sources.
	for s, i in in_.sources {
		if s.kind != .Package {continue}
		found := false
		for p in in_.pins {
			if p.key != s.key {continue}
			found = true
			if p.kind != s.kind {return .Foreign_Origin}
			if p.id != s.id || p.version != s.version || p.digest != walk.digests[i] {return .Pin_Mismatch}
		}
		if !found {return .Pin_Mismatch}
	}

	if err := add_builtin(c, in_.platform); err != .None {return err}
	if err := add_external(c, in_, &walk); err != .None {return err}

	slice.sort_by(c.rows[:], proc(a, b: Row) -> bool {return a.id < b.id})
	h: Hasher
	h_start(&h, "service-catalog-v1")
	h_u64(&h, u64(in_.platform))
	h_str(&h, in_.package_root)
	h_digest(&h, walk.digests[max(pkg_root, 0)])
	h_str(&h, in_.local_root)
	h_digest(&h, walk.digests[max(loc_root, 0)])
	h_u64(&h, u64(len(c.rows)))
	for r in c.rows {h_digest(&h, r.digest)}
	c.revision = h_end(&h)
	return .None
}

@(private)
check_budgets :: proc(in_: Input) -> Error {
	if len(in_.sources) > MAX_SOURCES || len(in_.pins) > MAX_SOURCES || len(in_.reserved) > MAX_LIST {return .Budget}
	edges, ops, total := 0, catalog.count(), 0
	for s in in_.sources {
		total += len(s.content)
		if len(s.content) > MAX_TOTAL_BYTES || total > MAX_TOTAL_BYTES {return .Budget}
		if len(s.children) > MAX_LIST {return .Budget}
		edges += len(s.children)
		ops += len(s.ops)
		for op in s.ops {
			if len(op.aliases) > MAX_LIST || len(op.args) > MAX_LIST {return .Budget}
		}
	}
	if edges > MAX_EDGES || ops > MAX_OPERATIONS {return .Budget}
	return .None
}

@(private)
index_of :: proc(sources: []Source, key: string) -> int {
	for s, i in sources {
		if s.key == key {return i}
	}
	return -1
}

@(private)
Walk :: struct {
	sources:   []Source,
	root_kind: Source_Kind,
	state:     [MAX_SOURCES]u8, // 0 new, 1 on stack, 2 done
	digests:   [MAX_SOURCES]Digest,
}

// Post-order walk. Children digests are final before the parent digest is taken.
@(private)
visit :: proc(w: ^Walk, i: int, depth: int) -> Error {
	if depth > MAX_DEPTH {return .Budget}
	s := w.sources[i]
	if w.root_kind == .Package && s.kind != .Package {return .Foreign_Origin}
	switch w.state[i] {
	case 2: return .None
	case 1: return .Cycle
	}
	w.state[i] = 1
	kids: [MAX_LIST]Digest
	for key, n in s.children {
		j := index_of(w.sources, key)
		if j < 0 {return .Missing_Edge}
		if err := visit(w, j, depth + 1); err != .None {return err}
		kids[n] = w.digests[j]
	}
	w.digests[i] = source_digest(s, kids[:len(s.children)])
	w.state[i] = 2
	return .None
}

@(private)
request_name :: proc "contextless" (t: catalog.Request_Tag) -> string {
	#partial switch t {
	case .Detect_Request: return "detect_request"
	case .Convert_Request: return "convert_request"
	}
	return ""
}

@(private)
result_name :: proc "contextless" (t: catalog.Result_Tag) -> string {
	#partial switch t {
	case .Classification: return "classification"
	case .Markdown: return "markdown"
	}
	return ""
}

@(private)
policy_choices := [?]string{"stop", "continue"}
@(private)
output_choices := [?]string{"json"}

@(private)
add_builtin :: proc(c: ^Catalog, platform: catalog.Platform) -> Error {
	table: [8]catalog.Descriptor
	n := catalog.count()
	if n > len(table) {return .Bad_Input}
	for i in 0 ..< n {table[i], _ = catalog.at(i)}
	if catalog.validate(table[:n]) != .None {return .Bad_Input}
	for d in table[:n] {
		if d.scopes != {.Read_Private_Directory} {return .Bad_Input}
		// Round trip through the exact lookup before projecting.
		if looked, ok := catalog.lookup(d.id, d.version); !ok || looked.id != d.id {return .Bad_Input}
		specs: [8]Arg_Spec
		k := 0
		specs[k] = {name = "authorize-read", kind = .Flag, required = true};k += 1
		specs[k] = {name = "directory", kind = .Text, required = true};k += 1
		specs[k] = {name = "file", kind = .Text, required = true, repeatable = true, min = 1, max = d.default_limits.documents};k += 1 // no flag raises the batch length
		specs[k] = {name = "policy", kind = .Text, choices = policy_choices[:]};k += 1
		specs[k] = {name = "max-input-kib", kind = .Number, min = 1, max = catalog.kib_ceiling(d.ceiling_limits.input_bytes)};k += 1
		if d.op == .Convert {
			specs[k] = {name = "max-output-kib", kind = .Number, min = 1, max = catalog.kib_ceiling(d.ceiling_limits.markdown_bytes)};k += 1
		}
		specs[k] = {name = "output", kind = .Text, choices = output_choices[:]};k += 1

		args, ok := own_args(c, specs[:k])
		if !ok {return .Out_Of_Memory}
		oh: Hasher
		h_start(&oh, "service-connector-v1")
		h_str(&oh, d.id)
		h_u64(&oh, u64(d.version))
		h_str(&oh, d.verb)
		h_u64(&oh, u64(d.op))
		h_u64(&oh, u64(d.request))
		h_u64(&oh, u64(d.result))
		h_u64(&oh, u64(d.delivery))
		h_u64(&oh, u64(transmute(u8)d.effect))
		h_u64(&oh, u64(transmute(u8)d.scopes))
		h_u64(&oh, u64(transmute(u8)d.platforms))
		h_u64(&oh, d.default_limits.input_bytes)
		h_u64(&oh, d.ceiling_limits.input_bytes)
		h_u64(&oh, d.ceiling_limits.markdown_bytes)
		h_u64(&oh, d.ceiling_limits.documents)

		row := Row {
			id            = d.id, // static table storage
			version       = d.version,
			kind          = "connector",
			origin        = .Builtin,
			origin_digest = h_end(&oh),
			required      = {.Read},
			input         = request_name(d.request),
			output        = result_name(d.result),
			args          = args,
			availability  = platform in d.platforms ? .Executable : .Unsupported_Platform,
		}
		row.digest = row_digest(row)
		if _, e := append(&c.rows, row); e != nil {return .Out_Of_Memory}
	}
	return .None
}

@(private)
Name :: struct {
	kind: Op_Kind,
	name: string,
}

@(private)
reserved_name :: proc(name: string, in_: Input) -> bool {
	if strings.has_prefix(name, "noko.") || strings.has_prefix(name, "kaiba") {return true}
	for i in 0 ..< catalog.count() {
		d, _ := catalog.at(i)
		if name == d.id || name == d.verb {return true}
	}
	for r in in_.reserved {
		if name == r {return true}
	}
	return false
}

@(private)
add_external :: proc(c: ^Catalog, in_: Input, w: ^Walk) -> Error {
	seen, serr := make([dynamic]Name, c.alloc)
	if serr != nil {return .Out_Of_Memory}
	defer delete(seen)
	for s, si in in_.sources {
		for op in s.ops {
			if len(op.name) == 0 || len(op.input) == 0 || len(op.output) == 0 || op.scopes == {} {return .Bad_Input}
			for a in op.args {
				if len(a.name) == 0 {return .Bad_Input}
			}
			names, nerr := make([]string, len(op.aliases) + 1, c.alloc)
			if nerr != nil {return .Out_Of_Memory}
			defer delete(names, c.alloc)
			names[0] = op.name
			copy(names[1:], op.aliases)
			for nm in names {
				if len(nm) == 0 {return .Bad_Input}
				if reserved_name(nm, in_) {return .Reserved_Alias}
				for p in seen {
					if p.kind == op.kind && p.name == nm {return .Duplicate_Alias}
				}
				if _, e := append(&seen, Name{op.kind, nm}); e != nil {return .Out_Of_Memory}
			}
			qualified, qerr := strings.concatenate({s.id, "/", op_kind_name(op.kind), "/", op.name}, c.alloc)
			if qerr != nil {return .Out_Of_Memory}
			if _, e := append(&c.strs, qualified); e != nil {
				delete(qualified, c.alloc)
				return .Out_Of_Memory
			}
			id := qualified
			version := parse_major(s.version)
			input, ok1 := own(c, op.input)
			output, ok2 := own(c, op.output)
			args, ok3 := own_args(c, op.args)
			if !(ok1 && ok2 && ok3) {return .Out_Of_Memory}
			required := op.scopes
			row := Row {
				id            = id,
				version       = version,
				kind          = op_kind_name(op.kind),
				origin        = .External,
				origin_digest = w.digests[si],
				required      = required,
				input         = input,
				output        = output,
				args          = args,
				availability  = .External_Handler_Missing,
			}
			row.digest = row_digest(row)
			if _, e := append(&c.rows, row); e != nil {return .Out_Of_Memory}
		}
	}
	return .None
}

// Leading numeric component of a SemVer string, 0 when absent. The full version string
// is bound by the source digest.
@(private)
parse_major :: proc(v: string) -> u32 {
	n: u32
	for ch in transmute([]u8)v {
		if ch < '0' || ch > '9' {break}
		n = n * 10 + u32(ch - '0')
		if n > 1 << 24 {break}
	}
	return n
}
