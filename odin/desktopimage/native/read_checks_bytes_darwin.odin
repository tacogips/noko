#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:crypto/sha2"
import "core:slice"

@(private = "file")
READ_MEMORY_BLOCK :: 1024 * 1024

@(private = "file")
READ_BYTE_LIMIT :: 16 * READ_MEMORY_BLOCK

// lifetime: bytes remain immutable through the synchronous check callbacks.
@(private)
read_digest :: proc(c: ^Read_Checks, bytes: []u8) -> (dd.Digest, Engine_Outcome) {
	if u64(len(bytes)) > HELD_SHA256_MAX_BYTES {
		return {}, read_stop(c, engine_refuse(.Bounds))
	}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	distance := READ_BYTE_LIMIT
	for offset := 0; offset < len(bytes); {
		if o := read_tick(c, 1); engine_bad(o) do return {}, o
		count := min(READ_MEMORY_BLOCK, distance, len(bytes) - offset)
		end := offset + count
		sha2.update(&hash, bytes[offset:end])
		offset = end
		distance -= count
		if offset < len(bytes) {
			if o := read_check(c, 0, distance == 0); engine_bad(o) do return {}, o
			if distance == 0 do distance = READ_BYTE_LIMIT
		}
	}
	digest: dd.Digest
	sha2.final(&hash, digest[:])
	if o := read_tick(c, 0); engine_bad(o) do return {}, o
	return digest, engine_ok()
}

// lifetime: both operands remain immutable through the synchronous check callbacks.
@(private)
read_equal :: proc(c: ^Read_Checks, a, b: []u8) -> (bool, Engine_Outcome) {
	if len(a) != len(b) || len(a) == 0 {
		if o := read_tick(c, 0); engine_bad(o) do return false, o
		return len(a) == len(b), engine_ok()
	}
	distance := READ_BYTE_LIMIT
	for offset := 0; offset < len(a); {
		if o := read_tick(c, 1); engine_bad(o) do return false, o
		// Charge the bytes visited in each operand.
		count := min(READ_MEMORY_BLOCK / 2, distance / 2, len(a) - offset)
		end := offset + count
		equal := slice.equal(a[offset:end], b[offset:end])
		offset = end
		distance -= 2 * count
		if o := read_check(c, 0, equal && offset < len(a) && distance == 0); engine_bad(o) {
			return false, o
		}
		if !equal do return false, engine_ok()
		if distance == 0 do distance = READ_BYTE_LIMIT
	}
	return true, engine_ok()
}
