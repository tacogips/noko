// Pure service catalog. It compiles the shipped connector table and already decoded
// external declarations into one immutable, digest-bound snapshot, filters it by a
// closed scope vocabulary and rechecks a selection against fresh material. It performs
// no filesystem, process, network or environment access and executes nothing.
// A declaration is never an executable operation. Only a visible shipped connector on
// a supported platform is executable.
package servicemanifest

import catalog "../connectors/catalog"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"

MAX_SOURCES :: 32
MAX_EDGES :: 64
MAX_DEPTH :: 8
MAX_OPERATIONS :: 128
MAX_LIST :: 64
MAX_TOTAL_BYTES :: 4 * 1024 * 1024

Digest :: [32]u8

// Closed vocabulary. Discover is the channel permission, Read maps to the connector
// scope Read_Private_Directory.
Scope :: enum u8 {
	Discover,
	Read,
}
Scopes :: bit_set[Scope;u8]

PROFILE_INSPECT :: "inspect"
PROFILE_READER :: "reader"

// Trusted local ceilings. Any other name is refused.
profile_ceiling :: proc "contextless" (name: string) -> (Scopes, bool) {
	switch name {
	case PROFILE_INSPECT: return {.Discover}, true
	case PROFILE_READER: return {.Discover, .Read}, true
	}
	return {}, false
}

parse_scope :: proc "contextless" (name: string) -> (Scope, bool) {
	switch name {
	case "discover": return .Discover, true
	case "read": return .Read, true
	}
	return .Discover, false
}

scope_name :: proc "contextless" (s: Scope) -> string {
	switch s {
	case .Discover: return "discover"
	case .Read: return "read"
	}
	return ""
}

Origin :: enum u8 {
	Builtin,
	External,
}

Availability :: enum u8 {
	Executable,
	Unsupported_Platform,
	External_Handler_Missing,
}

availability_reason :: proc "contextless" (a: Availability) -> string {
	switch a {
	case .Executable: return ""
	case .Unsupported_Platform: return "unsupported_platform"
	case .External_Handler_Missing: return "external_handler_missing"
	}
	return ""
}

Arg_Kind :: enum u8 {
	Flag,
	Text,
	Number,
}

// Typed argument contract. Bounds apply to Number only.
Arg_Spec :: struct {
	name:       string,
	kind:       Arg_Kind,
	required:   bool,
	repeatable: bool,
	min:        u64,
	max:        u64,
	choices:    []string,
}

Row :: struct {
	id:           string,
	version:      u32,
	kind:         string,
	origin:       Origin,
	origin_digest: Digest,
	digest:       Digest,
	required:     Scopes,
	input:        string,
	output:       string,
	args:         []Arg_Spec,
	availability: Availability,
}

Source_Kind :: enum u8 {
	Package,
	Local,
}

Op_Kind :: enum u8 {
	Action,
	Command,
}

op_kind_name :: proc "contextless" (k: Op_Kind) -> string {
	return k == .Action ? "action" : "command"
}

External_Op :: struct {
	kind:     Op_Kind,
	name:     string,
	input:    string,
	output:   string,
	scopes:   Scopes,
	aliases:  []string,
	args:     []Arg_Spec,
}

// One decoded source. `content` is the exact manifest bytes plus entrypoint bytes,
// inert data that is only hashed. `children` are keys of other sources.
Source :: struct {
	key:      string,
	kind:     Source_Kind,
	id:       string,
	version:  string,
	content:  []byte,
	children: []string,
	ops:      []External_Op,
}

// Host owned expectation for one source. It never comes from the plugin or a query.
Pin :: struct {
	key:     string,
	kind:    Source_Kind,
	id:      string,
	version: string,
	digest:  Digest,
}

Input :: struct {
	platform:     catalog.Platform,
	package_root: string, // key of the package parent
	local_root:   string, // key of the local parent
	sources:      []Source,
	pins:         []Pin, // required for every package source
	reserved:     []string, // extra names the host reserves
}

Error :: enum u8 {
	None,
	Bad_Input,
	Budget,
	Duplicate_Key,
	Missing_Edge,
	Cycle,
	Unreachable,
	Foreign_Origin,
	Pin_Mismatch,
	Duplicate_Alias,
	Reserved_Alias,
	Unknown_Id,
	Denied,
	Not_Granted,
	Out_Of_Memory,
}

Catalog :: struct {
	rows:      [dynamic]Row,
	revision:  Digest,
	alloc:     mem.Allocator,
	strs:      [dynamic]string,
	blocks:    [dynamic][]Arg_Spec,
	choices:   [dynamic][]string,
}

// -- hashing ---------------------------------------------------------------

@(private)
Hasher :: struct {
	ctx: sha2.Context_256,
}

@(private)
h_start :: proc(h: ^Hasher, domain: string) {
	sha2.init_256(&h.ctx)
	h_str(h, domain)
}

@(private)
h_u64 :: proc(h: ^Hasher, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {b[i] = u8(v >> (uint(i) * 8))}
	sha2.update(&h.ctx, b[:])
}

@(private)
h_str :: proc(h: ^Hasher, s: string) {
	h_u64(h, u64(len(s)))
	sha2.update(&h.ctx, transmute([]byte)s)
}

@(private)
h_bytes :: proc(h: ^Hasher, s: []byte) {
	h_u64(h, u64(len(s)))
	sha2.update(&h.ctx, s)
}

@(private)
h_digest :: proc(h: ^Hasher, value: Digest) {
	buf := value
	sha2.update(&h.ctx, buf[:])
}

@(private)
h_end :: proc(h: ^Hasher) -> (d: Digest) {
	sha2.final(&h.ctx, d[:])
	return
}

@(private)
h_args :: proc(h: ^Hasher, args: []Arg_Spec) {
	h_u64(h, u64(len(args)))
	for a in args {
		h_str(h, a.name)
		h_u64(h, u64(a.kind))
		h_u64(h, a.required ? 1 : 0)
		h_u64(h, a.repeatable ? 1 : 0)
		h_u64(h, a.min)
		h_u64(h, a.max)
		h_u64(h, u64(len(a.choices)))
		for c in a.choices {h_str(h, c)}
	}
}

@(private)
row_digest :: proc(r: Row) -> Digest {
	h: Hasher
	h_start(&h, "service-row-v1")
	h_str(&h, r.id)
	h_u64(&h, u64(r.version))
	h_str(&h, r.kind)
	h_u64(&h, u64(r.origin))
	h_digest(&h, r.origin_digest)
	h_u64(&h, u64(transmute(u8)r.required))
	h_str(&h, r.input)
	h_str(&h, r.output)
	h_args(&h, r.args)
	return h_end(&h)
}

@(private)
commitment :: proc(revision, row: Digest, granted: Scopes) -> Digest {
	h: Hasher
	h_start(&h, "service-selection-v1")
	h_digest(&h, revision)
	h_digest(&h, row)
	h_u64(&h, u64(transmute(u8)granted))
	return h_end(&h)
}

// Digest of one source over its identity, bytes, contracts and child digests.
@(private)
source_digest :: proc(s: Source, child_digests: []Digest) -> Digest {
	h: Hasher
	h_start(&h, "service-source-v1")
	h_u64(&h, u64(s.kind))
	h_str(&h, s.id)
	h_str(&h, s.version)
	h_bytes(&h, s.content)
	h_u64(&h, u64(len(s.ops)))
	for op in s.ops {
		h_u64(&h, u64(op.kind))
		h_str(&h, op.name)
		h_str(&h, op.input)
		h_str(&h, op.output)
		h_u64(&h, u64(transmute(u8)op.scopes))
		h_u64(&h, u64(len(op.aliases)))
		for a in op.aliases {h_str(&h, a)}
		h_args(&h, op.args)
	}
	h_u64(&h, u64(len(s.children)))
	for c, i in s.children {
		h_str(&h, c)
		h_digest(&h, child_digests[i])
	}
	return h_end(&h)
}

// Digest an inspected source exactly as a host pin must state it. Children must be
// supplied by key through `by_key`.
source_digest_of :: proc(sources: []Source, key: string) -> (d: Digest, ok: bool) {
	if len(sources) > MAX_SOURCES {return {}, false}
	memo: Memo
	return source_digest_rec(sources, key, &memo, 0)
}

@(private)
Memo :: struct {
	n:    int,
	keys: [MAX_SOURCES]string,
	vals: [MAX_SOURCES]Digest,
}

@(private)
source_digest_rec :: proc(sources: []Source, key: string, memo: ^Memo, depth: int) -> (Digest, bool) {
	if depth > MAX_DEPTH {return {}, false}
	for i in 0 ..< memo.n {
		if memo.keys[i] == key {return memo.vals[i], true}
	}
	for s in sources {
		if s.key != key {continue}
		if len(s.children) > MAX_LIST {return {}, false}
		kids: [MAX_LIST]Digest
		for c, i in s.children {
			d, ok := source_digest_rec(sources, c, memo, depth + 1)
			if !ok {return {}, false}
			kids[i] = d
		}
		d := source_digest(s, kids[:len(s.children)])
		if memo.n >= MAX_SOURCES {return {}, false}
		memo.keys[memo.n] = key
		memo.vals[memo.n] = d
		memo.n += 1
		return d, true
	}
	return {}, false
}

// -- compile ---------------------------------------------------------------

@(private)
own :: proc(c: ^Catalog, s: string) -> (string, bool) {
	out, err := strings.clone(s, c.alloc)
	if err != nil {return "", false}
	if _, e := append(&c.strs, out); e != nil {
		delete(out, c.alloc)
		return "", false
	}
	return out, true
}

// Copy a contract into owner storage, including choices.
@(private)
own_args :: proc(c: ^Catalog, specs: []Arg_Spec) -> (out: []Arg_Spec, ok: bool) {
	block, err := make([]Arg_Spec, len(specs), c.alloc)
	if err != nil {return nil, false}
	if _, e := append(&c.blocks, block); e != nil {
		delete(block, c.alloc)
		return nil, false
	}
	for s, i in specs {
		block[i] = s
		block[i].name = own(c, s.name) or_return
		if len(s.choices) > 0 {
			ch, cerr := make([]string, len(s.choices), c.alloc)
			if cerr != nil {return nil, false}
			if _, e := append(&c.choices, ch); e != nil {
				delete(ch, c.alloc)
				return nil, false
			}
			block[i].choices = ch
			for v, j in s.choices {ch[j] = own(c, v) or_return}
		}
	}
	return block, true
}

// Release everything the catalog owns. Safe on a zero or failed catalog.
close :: proc(c: ^Catalog) {
	for s in c.strs {delete(s, c.alloc)}
	for b in c.blocks {delete(b, c.alloc)}
	for ch in c.choices {delete(ch, c.alloc)}
	delete(c.strs)
	delete(c.blocks)
	delete(c.choices)
	delete(c.rows)
	c^ = {}
}
