package reviewpersist

import "core:crypto/sha2"

Digest :: [32]u8

@(private)
Hasher :: struct {
	ctx: sha2.Context_256,
}

@(private)
hasher_start :: proc(h: ^Hasher, domain: string) {
	sha2.init_256(&h.ctx)
	hash_bytes(h, transmute([]u8)domain)
}

@(private)
hash_u32 :: proc(h: ^Hasher, v: u32) {
	b: [4]u8
	for i in 0 ..< 4 {
		b[i] = u8((v >> uint(8 * i)) & 255)
	}
	sha2.update(&h.ctx, b[:])
}

// Every variable field is length prefixed so no two inputs share bytes.
@(private)
hash_bytes :: proc(h: ^Hasher, data: []u8) {
	hash_u32(h, u32(len(data)))
	sha2.update(&h.ctx, data)
}

@(private)
hasher_finish :: proc(h: ^Hasher) -> (d: Digest) {
	sha2.final(&h.ctx, d[:])
	return
}
