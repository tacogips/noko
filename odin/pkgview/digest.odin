// Framing of noko-pkg-sha256-v1 over normalized paths and streamed content.
package pkgview

import "core:crypto/sha2"
import "core:strings"

Framer :: struct {
	ctx: sha2.Context_256,
}

@(private)
put_u64 :: proc(f: ^Framer, value: u64) {
	raw: [8]u8
	for i in 0 ..< 8 {
		raw[i] = u8(value >> u64(56 - 8 * i))
	}
	sha2.update(&f.ctx, raw[:])
}

@(private)
put :: proc(f: ^Framer, text: string) {
	sha2.update(&f.ctx, transmute([]u8)text)
}

frame_begin :: proc(f: ^Framer, meta: string, file_count: u64) {
	sha2.init_256(&f.ctx)
	put(f, "noko-pkg-sha256-v1\x00meta\x00")
	put_u64(f, u64(len(meta)))
	put(f, meta)
	put(f, "files\x00")
	put_u64(f, file_count)
}

// Start one file. Exactly size content bytes must follow through frame_content.
frame_file :: proc(f: ^Framer, path: string, executable: bool, size: u64) {
	put(f, "file\x00")
	put_u64(f, u64(len(path)))
	put(f, path)
	flag := [1]u8{1 if executable else 0}
	sha2.update(&f.ctx, flag[:])
	put_u64(f, size)
}

frame_content :: proc(f: ^Framer, chunk: []u8) {
	sha2.update(&f.ctx, chunk)
}

// Lower case hex of a digest behind a prefix.
hex_text :: proc(digest: []u8, prefix: string, allocator := context.allocator) -> string {
	HEX := "0123456789abcdef"
	b := strings.builder_make(allocator)
	strings.write_string(&b, prefix)
	for c in digest {
		strings.write_byte(&b, HEX[c >> 4])
		strings.write_byte(&b, HEX[c & 15])
	}
	return strings.to_string(b)
}

frame_finish :: proc(f: ^Framer, allocator := context.allocator) -> string {
	out: [32]u8
	sha2.final(&f.ctx, out[:])
	return hex_text(out[:], "sha256:", allocator)
}

sha256_raw :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}
