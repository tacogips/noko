#+test
#+build darwin
package searchindex

import "core:testing"
import engine "engine"
import policy "policy"

@(private = "file")
sample :: proc(allocator := context.allocator) -> Manifest {
	inv := make([]Inv, 2, allocator)
	k0 := make([]u8, 8, allocator)
	k1 := make([]u8, 8, allocator)
	copy(k0, "item:001")
	copy(k1, "note:002")
	inv[0] = Inv{key = string(k0), fp = fingerprint("a", "b")}
	inv[1] = Inv{key = string(k1), fp = fingerprint("c", "")}
	ident := make([]u8, 5, allocator)
	copy(ident, "a\nb\x00c")
	v := policy.Vector{present = {true, false}, version = {7, 0}, principal = 1, epoch = 3}
	v.image[0][0] = 0xab
	lit_sha: [32]u8
	lit_sha[0] = 1
	word_sha: [32]u8
	word_sha[0] = 2
	return Manifest{allocator = allocator, generation = 4, vector = v, identity = string(ident), literal = {10, lit_sha}, word = {20, word_sha}, inv = inv}
}

@(test)
manifest_round_trips_exactly :: proc(t: ^testing.T) {
	m := sample()
	defer manifest_release(&m)
	bytes, ok := manifest_encode(&m, context.allocator)
	if !testing.expect(t, ok) {return}
	defer delete(bytes)
	back, dok := manifest_decode(bytes, context.allocator)
	if !testing.expect(t, dok) {return}
	defer manifest_release(&back)
	testing.expect_value(t, back.generation, u64(4))
	testing.expect(t, back.vector == m.vector)
	testing.expect_value(t, back.identity, m.identity)
	testing.expect_value(t, len(back.inv), 2)
	testing.expect(t, back.inv[0].fp == m.inv[0].fp && back.inv[1].key == "note:002")
}

@(test)
manifest_rejects_every_noncanonical_spelling :: proc(t: ^testing.T) {
	m := sample()
	defer manifest_release(&m)
	bytes, ok := manifest_encode(&m, context.allocator)
	if !testing.expect(t, ok) {return}
	defer delete(bytes)
	// A flipped byte is refused, or it is another canonical manifest whose bytes
	// differ, so the head digest rejects it. Every truncation is refused.
	for i in 0 ..< len(bytes) {
		changed := make([]u8, len(bytes))
		copy(changed, bytes)
		changed[i] = changed[i] ~ 0x01
		got, dok := manifest_decode(changed, context.allocator)
		if dok {
			again, eok := manifest_encode(&got, context.allocator)
			testing.expectf(t, eok && string(again) == string(changed), "flip at %d decoded to a non-canonical value", i)
			testing.expect(t, engine.digest(changed) != engine.digest(bytes))
			if eok {delete(again)}
			manifest_release(&got)
		}
		delete(changed)
	}
	for n in 0 ..< len(bytes) {
		got, dok := manifest_decode(bytes[:n], context.allocator)
		if dok {manifest_release(&got)}
		testing.expectf(t, !dok, "prefix %d accepted", n)
	}
	// Unsorted or duplicate keys are not a valid inventory.
	m.inv[0], m.inv[1] = m.inv[1], m.inv[0]
	swapped, sok := manifest_encode(&m, context.allocator)
	if sok {
		defer delete(swapped)
		got, dok := manifest_decode(swapped, context.allocator)
		if dok {manifest_release(&got)}
		testing.expect(t, !dok)
	}
}

@(test)
head_round_trips_and_rejects_noise :: proc(t: ^testing.T) {
	digest_bytes: [32]u8
	digest_bytes[0], digest_bytes[1], digest_bytes[2] = 5, 6, 7
	h := Head_File{generation = 9, manifest = digest_bytes}
	bytes, ok := head_encode(h, context.allocator)
	if !testing.expect(t, ok) {return}
	defer delete(bytes)
	back, dok := head_decode(bytes)
	testing.expect(t, dok && back == h)
	for i in 0 ..< len(bytes) {
		changed := make([]u8, len(bytes))
		copy(changed, bytes)
		changed[i] = changed[i] ~ 0x20
		got, gok := head_decode(changed)
		testing.expectf(t, !gok || got != h, "flip at %d kept the head", i)
		delete(changed)
	}
	_, zero := head_decode(transmute([]u8)string("noko-search-index-head 1\ngeneration 0\nmanifest 00\n"))
	testing.expect(t, !zero)
}

@(test)
fingerprint_separates_title_and_body :: proc(t: ^testing.T) {
	testing.expect(t, fingerprint("ab", "") != fingerprint("a", "b"))
	testing.expect(t, fingerprint("", "ab") != fingerprint("a", "b"))
	testing.expect(t, fingerprint("a", "b") == fingerprint("a", "b"))
}
