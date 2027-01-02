package reviewpersist

import "base:runtime"

// Typed review targets. Each gate owns an independent convergence history that
// reuses the fixed rules of converge.odin. The durable claim stays run wide and
// is never read from a per gate history. Invalid is the zero value and stands
// for the legacy untyped contract.

Target :: enum u8 {Invalid, Design, Implementation}

// A stored typed set is one target tag byte and then the canonical set bytes.
MAX_TARGETED_SET_BYTES :: 1 + MAX_SET_BYTES

target_valid :: proc "contextless" (t: Target) -> bool {
	return t == .Design || t == .Implementation
}

target_name :: proc "contextless" (t: Target) -> string {
	switch t {
	case .Design: return "design"
	case .Implementation: return "implementation"
	case .Invalid:
	}
	return "invalid"
}

target_parse :: proc "contextless" (text: string) -> (Target, bool) {
	switch text {
	case "design": return .Design, true
	case "implementation": return .Implementation, true
	}
	return .Invalid, false
}

Paired :: struct {
	design, implementation: Conv,
}

paired_create :: proc() -> Paired {
	return {design = conv_create(), implementation = conv_create()}
}

paired_history :: proc "contextless" (p: ^Paired, t: Target) -> ^Conv {
	if p == nil {return nil}
	switch t {
	case .Design: return &p.design
	case .Implementation: return &p.implementation
	case .Invalid:
	}
	return nil
}

paired_valid :: proc(p: Paired) -> bool {
	return conv_valid(p.design) && conv_valid(p.implementation)
}

// A committed rejection updates only the history of its repair destination.
paired_reject :: proc(p: ^Paired, destination: Target, set: Digest) -> Next {
	return conv_reject(paired_history(p, destination), set)
}

// An approval ends the streak of its own gate only.
paired_pass :: proc(p: ^Paired, gate: Target) -> bool {
	return conv_pass(paired_history(p, gate))
}

// Bind the target and the length prefixed set under a domain of their own.
target_set_digest :: proc(t: Target, set: []u8) -> Digest {
	h: Hasher
	hasher_start(&h, "noko-review-target-findings-2")
	tag := [1]u8{u8(t)}
	hash_bytes(&h, tag[:])
	hash_bytes(&h, set)
	return hasher_finish(&h)
}

// A proof of one gate never equals a proof of the other gate.
target_proof_digest :: proc(t: Target, proof: Digest) -> Digest {
	h: Hasher
	hasher_start(&h, "noko-review-target-proof-2")
	tag := [1]u8{u8(t)}
	hash_bytes(&h, tag[:])
	raw := proof
	hash_bytes(&h, raw[:])
	return hasher_finish(&h)
}

// The caller owns the returned bytes. Nil means no memory or a bad input.
tagged_set :: proc(t: Target, set: []u8, allocator: runtime.Allocator) -> []u8 {
	if !target_valid(t) || len(set) == 0 || len(set) > MAX_SET_BYTES {return nil}
	out := make([]u8, 1 + len(set), allocator)
	if out == nil {return nil}
	out[0] = u8(t)
	copy(out[1:], set)
	return out
}

// Accept only the wanted tag and exact canonical bytes. The set borrows blob.
tagged_set_valid :: proc(blob: []u8, want: Target) -> (set: []u8, digest: Digest, ok: bool) {
	if !target_valid(want) || len(blob) < 2 || blob[0] != u8(want) {return nil, {}, false}
	if _, canonical := set_valid(blob[1:]); !canonical {return nil, {}, false}
	return blob[1:], target_set_digest(want, blob[1:]), true
}
