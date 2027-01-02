#+build darwin
package workflowregister_local

import "core:crypto/sha2"
import catalog "../../catalog"

// The operation commits to the actual public argv tail in order, including
// the reserved store and number. Every operand is length framed.
catalog_operation_digest :: proc(args: []string) -> (digest: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string("noko-desktop-catalog-argv-1"))
	hash_length(&h, len(args))
	for arg in args {
		hash_length(&h, len(arg))
		sha2.update(&h, transmute([]u8)arg)
	}
	sha2.final(&h, digest[:])
	return
}

// The displayed request digest uses a placeholder run number, distinct from
// the final operation digest. Agent bindings are in public profile order,
// followed by the read-only executable, workspace and home pin commitment.
catalog_preview_digest :: proc(pair: catalog.Digest_Pair, request, paths: [32]u8, agent_bindings: [][32]u8) -> (digest: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)string("noko-desktop-catalog-preview-1"))
	pair := pair
	request, paths := request, paths
	sha2.update(&h, pair.revision[:])
	sha2.update(&h, pair.instance[:])
	sha2.update(&h, request[:])
	sha2.update(&h, paths[:])
	hash_length(&h, len(agent_bindings))
	for &binding in agent_bindings {sha2.update(&h, binding[:])}
	sha2.final(&h, digest[:])
	return
}

@(private)
hash_length :: proc(h: ^sha2.Context_256, n: int) {
	buf: [8]u8
	for &b, i in buf {b = u8(u64(n) >> u64(8*(7-i)))}
	sha2.update(h, buf[:])
}
