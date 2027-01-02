// Raw DEFLATE and CRC-32 through the system zlib.
package pkgarchive

import "core:c"

foreign import libz "system:z"

@(private)
Z_Stream :: struct {
	next_in:   [^]u8,
	avail_in:  c.uint,
	total_in:  c.ulong,
	next_out:  [^]u8,
	avail_out: c.uint,
	total_out: c.ulong,
	msg:       cstring,
	state:     rawptr,
	zalloc:    rawptr,
	zfree:     rawptr,
	opaque:    rawptr,
	data_type: c.int,
	adler:     c.ulong,
	reserved:  c.ulong,
}

@(default_calling_convention = "c")
foreign libz {
	@(private)
	zlibVersion :: proc() -> cstring ---
	@(private)
	deflateInit2_ :: proc(stream: ^Z_Stream, level, method, window_bits, mem_level, strategy: c.int, version: cstring, size: c.int) -> c.int ---
	@(private)
	deflate :: proc(stream: ^Z_Stream, flush: c.int) -> c.int ---
	@(private)
	deflateEnd :: proc(stream: ^Z_Stream) -> c.int ---
	@(private)
	inflateInit2_ :: proc(stream: ^Z_Stream, window_bits: c.int, version: cstring, size: c.int) -> c.int ---
	@(private)
	inflate :: proc(stream: ^Z_Stream, flush: c.int) -> c.int ---
	@(private)
	inflateEnd :: proc(stream: ^Z_Stream) -> c.int ---
	@(private, link_name = "crc32")
	z_crc32 :: proc(crc: c.ulong, data: [^]u8, length: c.uint) -> c.ulong ---
}

@(private)
Z_OK :: 0
@(private)
Z_STREAM_END :: 1
@(private)
Z_BUF_ERROR :: -5
@(private)
Z_NO_FLUSH :: 0
@(private)
Z_FINISH :: 4
@(private)
Z_DEFLATED :: 8
@(private)
RAW_WINDOW_BITS :: -15
@(private)
LEVEL :: 6
@(private)
MEMORY_LEVEL :: 8

// Running CRC-32. Chunks are at most CHUNK bytes.
@(private)
crc_update :: proc(crc: u32, data: []u8) -> u32 {
	if len(data) == 0 {return crc}
	return u32(z_crc32(c.ulong(crc), raw_data(data), c.uint(len(data))))
}
