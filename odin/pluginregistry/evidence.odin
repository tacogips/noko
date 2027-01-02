// The installer-owned verified release sidecar and the installed tree digest.
// This package performs no IO and verifies no publisher signature.
package pluginregistry

import "base:runtime"
import "core:crypto/sha2"

Release_Identity :: struct {
	registry, plugin, version, target, artifact_sha256: string,
}

// Strings view text, which this value owns. record spans view the sidecar.
Verified :: struct {
	identity:    Release_Identity,
	tree_digest: string,
	record:      Record,
	text:        [dynamic]u8,
}

destroy_verified :: proc(v: ^Verified) {
	delete(v.text)
	v^ = {}
}

@(private)
HEX_DIGEST_BYTES :: 64

@(private)
hex_shaped :: proc(s: string) -> bool {
	if len(s) != HEX_DIGEST_BYTES {return false}
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

// Exactly the named members of an object, returned in the order of names.
@(private)
exact_members :: proc(p: ^Parser, object: int, names: []string, out: []int) -> bool {
	if p.nodes[object].kind != .Object {return false}
	for &node in out {node = -1}
	for c := p.nodes[object].first; c >= 0; c = p.nodes[c].next {
		key := node_key(p, c)
		known := false
		for name, i in names {
			if name != key {continue}
			out[i] = c
			known = true
			break
		}
		if !known {return false}
	}
	for node in out {
		if node < 0 {return false}
	}
	return true
}

@(private)
member_text :: proc(p: ^Parser, node: int) -> (string, bool) {
	if p.nodes[node].kind != .String {return "", false}
	return node_string(p, node), true
}

@(private)
read_verified :: proc(p: ^Parser, store: string, v: ^Verified) -> bool {
	top_names := [?]string{"record", "signature_sha256", "installed_dir_digest", "release_id"}
	release_names := [?]string{"registry", "plugin", "version", "target", "artifact_sha256"}
	top: [len(top_names)]int
	release: [len(release_names)]int
	if !exact_members(p, 0, top_names[:], top[:]) {return false}
	if !decode_record(p, top[0], store, &v.record) {return false}
	signature := member_text(p, top[1]) or_return
	v.tree_digest = member_text(p, top[2]) or_return
	if !hex_shaped(signature) || !hex_shaped(v.tree_digest) {return false}
	if !exact_members(p, top[3], release_names[:], release[:]) {return false}
	id := &v.identity
	id.registry = member_text(p, release[0]) or_return
	id.plugin = member_text(p, release[1]) or_return
	id.version = member_text(p, release[2]) or_return
	id.target = member_text(p, release[3]) or_return
	id.artifact_sha256 = member_text(p, release[4]) or_return
	return id.registry != "" && id.target != "" && hex_shaped(id.artifact_sha256)
}

// src and store are borrowed. src must outlive the record spans.
decode_verified :: proc(src, store: string, allocator: runtime.Allocator) -> (v: Verified, status: Status) {
	if len(src) > MAX_DOCUMENT_BYTES {return {}, .Limit}
	p: Parser
	ok := parse_json(&p, src, allocator)
	// The decoded text moves to the value, so only the nodes are freed here.
	built := Verified{text = p.text}
	defer delete(p.nodes)
	switch {
	case p.oom:
		status = .Memory
	case !ok || !read_verified(&p, store, &built):
		status = .Invalid_Document
	}
	if status != .Ok {
		destroy_verified(&built)
		return {}, status
	}
	return built, .Ok
}

// Every member of both records, compared by presence and compact spelling.
same_record :: proc(
	a_src: string,
	a: ^Record,
	b_src: string,
	b: ^Record,
	allocator: runtime.Allocator,
) -> (
	same: bool,
	status: Status,
) {
	left := make([dynamic]u8, allocator)
	defer delete(left)
	right := make([dynamic]u8, allocator)
	defer delete(right)
	for field in Field {
		x, y := a.spans[field], b.spans[field]
		if (x.end == 0) != (y.end == 0) {return false, .Ok}
		if x.end == 0 {continue}
		clear(&left)
		clear(&right)
		if !put_compact(&left, a_src[x.start:x.end]) || !put_compact(&right, b_src[y.start:y.end]) {
			return false, .Memory
		}
		if string(left[:]) != string(right[:]) {return false, .Ok}
	}
	return true, .Ok
}

@(private)
hash_u64 :: proc(ctx: ^sha2.Context_256, value: u64) {
	bytes: [8]u8
	for i in 0 ..< len(bytes) {bytes[i] = u8(value >> uint(8 * (len(bytes) - 1 - i)))}
	sha2.update(ctx, bytes[:])
}

// The historical tree digest of a tree holding exactly one regular file.
single_file_tree_digest :: proc(name: string, mode: u32, content: []u8) -> (out: [HEX_DIGEST_BYTES]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	hash_u64(&ctx, u64(len(name)))
	sha2.update(&ctx, transmute([]u8)name)
	permissions := mode & 0o777
	word := [4]u8{u8(permissions >> 24), u8(permissions >> 16), u8(permissions >> 8), u8(permissions)}
	sha2.update(&ctx, word[:])
	kind := [1]u8{'f'}
	sha2.update(&ctx, kind[:])
	hash_u64(&ctx, u64(len(content)))
	sha2.update(&ctx, content)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for b, i in sum {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return
}

// The historical UTC spelling of an instant, viewing buf.
utc_text :: proc(at: Instant, buf: ^[40]u8) -> string {
	return format_instant(at, buf)
}
