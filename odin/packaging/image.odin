package packaging

import "core:strings"

Os_Version :: struct {
	major, minor: u16,
}

@(private)
MACH_MAGIC_64 :: 0xfeed_facf
@(private)
CPU_ARM64 :: 0x0100_000c
@(private)
CPU_X64 :: 0x0100_0007
@(private)
FILE_EXECUTE :: 2
@(private)
HEADER_BYTES :: 32
@(private)
MAX_COMMANDS :: 4096
@(private)
LC_LOAD_DYLIB :: 0x0000_000c
@(private)
LC_LAZY_LOAD_DYLIB :: 0x0000_0020
@(private)
LC_LOAD_WEAK_DYLIB :: 0x8000_0018
@(private)
LC_REEXPORT_DYLIB :: 0x8000_001f
@(private)
LC_LOAD_UPWARD_DYLIB :: 0x8000_0023
@(private)
LC_CODE_SIGNATURE :: 0x0000_001d
@(private)
LC_BUILD_VERSION :: 0x0000_0032
@(private)
PLATFORM_MACOS :: 1

// A little-endian u32 at `at`, or false when it does not lie inside `data`.
@(private)
u32_at :: proc(data: []u8, at: int) -> (u32, bool) {
	if len(data) < 4 || at < 0 || at > len(data) - 4 {
		return 0, false
	}
	return u32(data[at]) | u32(data[at + 1]) << 8 | u32(data[at + 2]) << 16 | u32(data[at + 3]) << 24, true
}

@(private)
system_library :: proc(path: string) -> bool {
	if !strings.has_prefix(path, "/usr/lib/") && !strings.has_prefix(path, "/System/Library/") {
		return false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {
			return false
		}
	}
	return true
}

// Accepts a thin 64-bit Mach-O executable for `t` that carries a code signature
// and loads system libraries only. Returns the oldest macOS it runs on.
inspect_image :: proc(image: []u8, t: Target) -> (min_os: Os_Version, err: Error) {
	if len(image) > MAX_IMAGE_BYTES {
		return {}, .Too_Large
	}
	if len(image) < HEADER_BYTES {
		return {}, .Image_Format
	}
	magic, _ := u32_at(image, 0)
	cpu, _ := u32_at(image, 4)
	kind, _ := u32_at(image, 12)
	count, _ := u32_at(image, 16)
	total, _ := u32_at(image, 20)
	if magic != MACH_MAGIC_64 {
		return {}, .Image_Format
	}
	if cpu != (t == .Darwin_Arm64 ? u32(CPU_ARM64) : u32(CPU_X64)) {
		return {}, .Image_Target
	}
	if kind != FILE_EXECUTE || count < 1 || count > MAX_COMMANDS || int(total) > len(image) - HEADER_BYTES {
		return {}, .Image_Format
	}
	rest := image[HEADER_BYTES:][:int(total)]
	builds, signatures := 0, 0
	for _ in 0 ..< count {
		command, has_command := u32_at(rest, 0)
		size, has_size := u32_at(rest, 4)
		if !has_command || !has_size || size < 8 || size % 8 != 0 || int(size) > len(rest) {
			return {}, .Image_Format
		}
		body := rest[:int(size)]
		rest = rest[int(size):]
		switch command {
		case LC_LOAD_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB:
			offset, has_offset := u32_at(body, 8)
			if size < 24 || !has_offset || offset < 24 || int(offset) >= len(body) {
				return {}, .Image_Format
			}
			name := string(body[int(offset):])
			end := strings.index_byte(name, 0)
			if end < 0 {
				return {}, .Image_Format
			}
			if !system_library(name[:end]) {
				return {}, .Image_Library
			}
		case LC_BUILD_VERSION:
			platform, has_platform := u32_at(body, 8)
			version, has_version := u32_at(body, 12)
			if size < 24 || !has_platform || !has_version {
				return {}, .Image_Format
			}
			if platform != PLATFORM_MACOS {
				return {}, .Image_System
			}
			min_os = {u16(version >> 16), u16(version >> 8 & 0xff)}
			builds += 1
		case LC_CODE_SIGNATURE:
			offset, has_offset := u32_at(body, 8)
			length, has_length := u32_at(body, 12)
			// The signature data must exist: an empty placeholder is not one.
			if size != 16 || !has_offset || !has_length {
				return {}, .Image_Format
			}
			if length == 0 || int(offset) > len(image) || int(length) > len(image) - int(offset) {
				return {}, .Image_Unsigned
			}
			signatures += 1
		}
	}
	if len(rest) != 0 {
		return {}, .Image_Format
	}
	if signatures != 1 {
		return {}, .Image_Unsigned
	}
	if builds != 1 {
		return {}, .Image_System
	}
	return min_os, .None
}
