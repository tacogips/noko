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

// Completed includes ordinary image refusals. Invalid_Argument and Vetoed
// both carry a zero version and Image_Format.
Inspection_State :: enum {
	Invalid_Argument,
	Vetoed,
	Completed,
}

@(private = "file")
Inspection :: struct {
	data: rawptr,
	proceed: proc(rawptr, u64, bool) -> bool,
	stopped: bool,
}

@(private = "file")
inspection_tick :: proc(check: ^Inspection, units: u64, force := false) -> bool {
	check.stopped = !check.proceed(check.data, units, force)
	return !check.stopped
}

@(private = "file")
SCAN_BYTES :: 1024 * 1024
@(private = "file")
SCAN_COMPONENTS :: 256
@(private = "file")
POLL_BYTES :: 16 * SCAN_BYTES

@(private = "file")
checked_name_end :: proc(name: string, check: ^Inspection) -> int {
	until_poll := POLL_BYTES
	at := 0
	for at < len(name) {
		if !inspection_tick(check, 1) do return -1
		span := min(len(name) - at, SCAN_BYTES, until_poll)
		end := strings.index_byte(name[at:at + span], 0)
		if end < 0 && span == len(name) - at {
			return -1
		}
		until_poll -= end < 0 ? span : end + 1
		if !inspection_tick(check, 0, until_poll == 0) do return -1
		if end >= 0 do return at + end
		if until_poll == 0 do until_poll = POLL_BYTES
		at += span
	}
	return -1
}

@(private = "file")
checked_system_library :: proc(path: string, check: ^Inspection) -> bool {
	if !strings.has_prefix(path, "/usr/lib/") && !strings.has_prefix(path, "/System/Library/") {
		return false
	}
	until_poll := POLL_BYTES
	begin, at := 0, 0
	for at < len(path) {
		if !inspection_tick(check, 1) do return false
		end := at + min(len(path) - at, SCAN_BYTES, until_poll)
		start := at
		components := 0
		parent := false
		for at < end && components < SCAN_COMPONENTS {
			if path[at] == '/' {
				parent = path[begin:at] == ".."
				begin = at + 1
				components += 1
			}
			at += 1
			if parent do break
		}
		// The final component has no delimiter and may span several blocks.
		if at == len(path) && begin < at {
			parent = parent || path[begin:at] == ".."
		}
		if parent do return false
		until_poll -= at - start
		if !inspection_tick(check, 0, until_poll == 0) do return false
		if until_poll == 0 do until_poll = POLL_BYTES
	}
	return true
}

// Accepts a thin 64-bit Mach-O executable for `t` that carries a code signature
// and loads system libraries only. Returns the oldest macOS it runs on.
inspect_image :: proc(image: []u8, t: Target) -> (min_os: Os_Version, err: Error) {
	return inspect_image_impl(image, t, nil, false)
}

// Inspects bytes borrowed for this call. The callback and its data are borrowed
// synchronously. Keep the input stable through the final callback. Each work
// block charges one unit on entry and zero on successful return. Force marks
// each 16 MiB boundary within a byte pass while the inspection remains valid.
// A local refusal or a false callback ends sampling.
inspect_image_checked :: proc(bytes: []u8, t: Target, data: rawptr,
	proceed: proc(rawptr, u64, bool) -> bool) -> (Os_Version, Error, Inspection_State) {
	if data == nil || proceed == nil {
		return {}, .Image_Format, .Invalid_Argument
	}
	check := Inspection{data = data, proceed = proceed}
	if !inspection_tick(&check, 1) do return {}, .Image_Format, .Vetoed
	version, err := inspect_image_impl(bytes, t, &check, true)
	if check.stopped || (err == .None && !inspection_tick(&check, 0)) {
		return {}, .Image_Format, .Vetoed
	}
	return version, err, .Completed
}

@(private = "file")
inspect_image_impl :: proc(image: []u8, t: Target, check: ^Inspection, $checked: bool) -> (min_os: Os_Version, err: Error) {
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
	when checked {
		if !inspection_tick(check, 0) do return {}, .Image_Format
	}
	rest := image[HEADER_BYTES:][:int(total)]
	builds, signatures := 0, 0
	for remaining := count; remaining > 0; remaining -= 1 {
		when checked {
			if !inspection_tick(check, 1) do return {}, .Image_Format
		}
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
			// Bytes after the first NUL and unknown command payloads
			// are opaque to this parser, even in the checked path.
			when checked {
				end := checked_name_end(name, check)
				if end < 0 do return {}, .Image_Format
				if !checked_system_library(name[:end], check) do return {}, .Image_Library
			} else {
				end := strings.index_byte(name, 0)
				if end < 0 {
					return {}, .Image_Format
				}
				if !system_library(name[:end]) {
					return {}, .Image_Library
				}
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
		when checked {
			if remaining > 1 && !inspection_tick(check, 0) do return {}, .Image_Format
		}
	}
	// The last command also determines whether the command table is valid.
	// Classify those refusals before sampling its successful return.
	if len(rest) != 0 {
		return {}, .Image_Format
	}
	if signatures != 1 {
		return {}, .Image_Unsigned
	}
	if builds != 1 {
		return {}, .Image_System
	}
	when checked {
		if !inspection_tick(check, 0) do return {}, .Image_Format
	}
	return min_os, .None
}
