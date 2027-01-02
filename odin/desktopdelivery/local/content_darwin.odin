#+build darwin
package deliverylocal

import "core:fmt"
import "core:strings"
import dd ".."
import "../../packaging"

@(private)
ROLE_LEAF :: [dd.Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}

@(private)
be32_at :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) << 24 | u32(data[at+1]) << 16 | u32(data[at+2]) << 8 | u32(data[at+3])
}

@(private)
le32_at :: proc(data: []u8, at: int) -> u32 {
	return u32(data[at]) | u32(data[at+1]) << 8 | u32(data[at+2]) << 16 | u32(data[at+3]) << 24
}

@(private)
version_core :: proc(full: string) -> string {
	if len(full) == 0 || len(full) > dd.MAX_VERSION_BYTES do return ""
	core, rest := full, ""
	for ch, index in full {
		if ch == '-' || ch == '+' {
			core, rest = full[:index], full[index:]
			break
		}
	}
	if !packaging.valid_version(core) do return ""
	if strings.has_prefix(rest, "-") {
		prerelease := rest[1:]
		plus := strings.index_byte(prerelease, '+')
		rest = ""
		if plus >= 0 do prerelease, rest = prerelease[:plus], prerelease[plus:]
		if !version_identifiers(prerelease, true) do return ""
	}
	if rest != "" && !version_identifiers(rest[1:], false) do return ""
	return core
}

@(private)
version_identifiers :: proc(s: string, prerelease: bool) -> bool {
	if s == "" || s[len(s)-1] == '.' do return false
	rest := s
	for part in strings.split_iterator(&rest, ".") {
		if part == "" do return false
		numeric := true
		for c in transmute([]u8)part {
			if c >= '0' && c <= '9' do continue
			numeric = false
			if !(c >= 'A' && c <= 'Z') && !(c >= 'a' && c <= 'z') && c != '-' do return false
		}
		if prerelease && numeric && len(part) > 1 && part[0] == '0' do return false
	}
	return true
}

@(private = "file")
CONTENT_BLOCK_BYTES :: 1024 * 1024
@(private = "file")
CONTENT_POLL_BYTES :: 16 * CONTENT_BLOCK_BYTES
@(private = "file")
CONTENT_BLOCK_COMPONENTS :: 256

@(private = "file")
content_tick :: #force_inline proc(check: ^Read_Progress_Check, $checked: bool, units: u64, force := false) -> bool {
	when checked do return read_progress_tick(check, units, force)
	return true
}

@(private = "file")
content_reject :: #force_inline proc(check: ^Read_Progress_Check, $checked: bool, err: dd.Error) -> bool {
	when checked do read_progress_fail(check, err)
	return false
}

@(private = "file")
image_inspection_tick :: proc(data: rawptr, units: u64, force: bool) -> bool {
	return read_progress_tick(cast(^Read_Progress_Check)data, units, force)
}

@(private)
valid_image :: proc(bytes: []u8) -> bool {
	return valid_image_impl(bytes, nil, false)
}

// No product loads rely on LC_RPATH, executable-relative or local libraries.
// Reject unknown commands so a future path-bearing command requires review.
@(private)
valid_image_impl :: proc(bytes: []u8, check: ^Read_Progress_Check, $checked: bool) -> bool {
	when checked {
		if !read_progress_ready(check) do return false
		// lifetime: the check and executable bytes are borrowed through this
		// synchronous nested inspection, including its last callback.
		_, err, state := packaging.inspect_image_checked(bytes, .Darwin_Arm64, check, image_inspection_tick)
		switch state {
		case .Invalid_Argument, .Vetoed:
			// Vetoed usually has the cause saved by the adapter. Fence a
			// missing cause without replacing an existing error.
			return content_reject(check, checked, .Invalid)
		case .Completed:
			if err != .None do return content_reject(check, checked, .Image)
		}
	} else {
		_, err := packaging.inspect_image(bytes, .Darwin_Arm64)
		if err != .None do return false
	}

	if !content_tick(check, checked, 1) do return false
	if le32_at(bytes, 8) != 0 do return content_reject(check, checked, .Image)
	commands_end := 32 + int(le32_at(bytes, 20))
	count := le32_at(bytes, 16)
	at := 32
	dylinker := false
	if !content_tick(check, checked, 0) do return false
	for i in 0 ..< count {
		if !content_tick(check, checked, 1) do return false
		cmd := le32_at(bytes, at)
		size := int(le32_at(bytes, at + 4))
		payload := bytes[at:at+size]
		at += size
		switch cmd {
		case 0x32: // LC_BUILD_VERSION, including patch and complete tool array.
			if le32_at(payload, 12) > 0x000e_0000 || le32_at(payload, 12) >> 16 == 0 ||
				(size - 24) % 8 != 0 || le32_at(payload, 20) != u32((size - 24) / 8) {
				return content_reject(check, checked, .Image)
			}
		case 0x1d:
			if int(le32_at(payload, 8)) < commands_end do return content_reject(check, checked, .Image)
		case 0x0e: // LC_LOAD_DYLINKER
			if dylinker || size < 16 do return content_reject(check, checked, .Image)
			path := load_path_impl(payload, 12, check, checked)
			if path == "" do return false
			if path != "/usr/lib/dyld" do return content_reject(check, checked, .Image)
			dylinker = true
		case 0x0c, 0x20, 0x80000018, 0x8000001f, 0x80000023:
			path := load_path_impl(payload, 24, check, checked)
			if path == "" do return false
			if !load_components(path, check, checked) do return false
		case 0x02, 0x0b, 0x19, 0x1b, 0x21, 0x22, 0x26, 0x29, 0x2b, 0x2c,
		     0x2e, 0x31, 0x33, 0x34, 0x36, 0x37, 0x80000022, 0x80000028,
		     0x80000033, 0x80000034:
			// Non-path information used by dyld, debuggers or the linker.
		case:
			return content_reject(check, checked, .Image)
		}
		if i + 1 == count && !dylinker do return content_reject(check, checked, .Image)
		if !content_tick(check, checked, 0) do return false
	}
	return dylinker
}

@(private)
load_path :: proc(command: []u8, minimum: int) -> string {
	return load_path_impl(command, minimum, nil, false)
}

// The path borrows command bytes for the remainder of the owning scan.
@(private = "file")
load_path_impl :: proc(command: []u8, minimum: int, check: ^Read_Progress_Check, $checked: bool) -> string {
	if len(command) <= minimum {
		content_reject(check, checked, .Image)
		return ""
	}
	offset := int(le32_at(command, 8))
	if offset < minimum || offset >= len(command) {
		content_reject(check, checked, .Image)
		return ""
	}
	tail := command[offset:]
	end := -1
	at := 0
	for at < len(tail) {
		if !content_tick(check, checked, 1) do return ""
		span := len(tail) - at
		when checked do span = min(span, CONTENT_BLOCK_BYTES, CONTENT_POLL_BYTES - at % CONTENT_POLL_BYTES)
		for c, i in tail[at:at+span] {
			if end >= 0 {
				if c == 0 do continue
			} else if c == 0 && at+i > 0 {
				end = at+i
				continue
			} else if c >= 0x21 && c <= 0x7e && c != '\\' {
				continue
			}
			content_reject(check, checked, .Image)
			return ""
		}
		at += span
		if at == len(tail) && end < 0 {
			content_reject(check, checked, .Image)
			return ""
		}
		when checked {
			if !read_progress_tick(check, 0, at % CONTENT_POLL_BYTES == 0) do return ""
		}
	}
	return string(tail[:end])
}

@(private = "file")
load_components :: proc(path: string, check: ^Read_Progress_Check, $checked: bool) -> bool {
	if !strings.has_prefix(path, "/usr/lib/") && !strings.has_prefix(path, "/System/Library/") {
		return content_reject(check, checked, .Image)
	}
	rest := path[1:]
	if rest[len(rest)-1] == '/' do return content_reject(check, checked, .Image)
	// The byte distance belongs to this pass. A unit block can end
	// without resetting it, and a byte cut can end inside a leaf.
	until_poll := CONTENT_POLL_BYTES
	scanned := 0
	for len(rest) != 0 {
		if !content_tick(check, checked, 1) do return false
		for _ in 0..<CONTENT_BLOCK_COMPONENTS {
			// valid_leaf rejects lengths above 255. Search just far enough
			// to accept a delimiter immediately after a maximum-size leaf.
			span := min(len(rest), 256)
			when checked do span = min(span, scanned + until_poll)
			end := strings.index_byte(rest[scanned:span], '/')
			if end < 0 {
				when checked {
					if span < len(rest) && span < 256 {
						// The cut fell inside this leaf. Keep its start for
						// validation and resume the delimiter search at the cut.
						scanned = span
						until_poll = 0
						break
					}
				}
				end = len(rest)
			} else {
				end += scanned
			}
			if !valid_leaf(rest[:end]) do return content_reject(check, checked, .Image)
			consumed := end
			if end < len(rest) do consumed += 1 // Include the separator.
			rest = rest[consumed:]
			when checked {
				until_poll -= consumed - scanned
				scanned = 0
				if until_poll == 0 do break
			}
			if len(rest) == 0 do break
		}
		if !content_tick(check, checked, 0, until_poll == 0) do return false
		when checked {
			if until_poll == 0 do until_poll = CONTENT_POLL_BYTES
		}
	}
	return true
}

@(private)
PLIST_PREFIX :: #load("../../../packaging/desktop/stage-info.plist.in", string)

@(private)
render_plist :: proc(version: string, build_number: u64, buffer: []u8) -> string {
	short := version_core(version)
	if short == "" || build_number == 0 do return ""
	// The only interpolated fields are digits and dots, so XML metacharacters
	// cannot enter the serialization.
	return fmt.bprintf(buffer, PLIST_PREFIX, short, build_number)
}

foreign import delivery_cf "system:CoreFoundation.framework"
foreign import delivery_images "system:ImageIO.framework"
foreign import delivery_cg "system:CoreGraphics.framework"
@(default_calling_convention = "c")
foreign delivery_cf {
	@(private = "file", link_name = "CFDataCreate")
	icon_data :: proc(allocator: rawptr, bytes: [^]u8, size: int) -> rawptr ---
	@(private = "file", link_name = "CFDataGetLength")
	icon_data_size :: proc(data: rawptr) -> int ---
	@(private = "file", link_name = "CFRelease")
	icon_release :: proc(resource: rawptr) ---
}
@(default_calling_convention = "c")
foreign delivery_images {
	@(private = "file", link_name = "CGImageSourceCreateWithData")
	icon_source :: proc(data, options: rawptr) -> rawptr ---
	@(private = "file", link_name = "CGImageSourceCreateImageAtIndex")
	icon_decode :: proc(source: rawptr, index: uint, options: rawptr) -> rawptr ---
	@(private = "file", link_name = "CGImageSourceGetStatusAtIndex")
	icon_status :: proc(source: rawptr, index: uint) -> i32 ---
	@(private = "file", link_name = "CGImageSourceGetCount")
	icon_count :: proc(source: rawptr) -> uint ---
}
@(default_calling_convention = "c")
foreign delivery_cg {
	@(private = "file", link_name = "CGImageGetWidth")
	icon_width :: proc(image: rawptr) -> uint ---
	@(private = "file", link_name = "CGImageGetHeight")
	icon_height :: proc(image: rawptr) -> uint ---
	@(private = "file", link_name = "CGImageGetDataProvider")
	icon_provider :: proc(image: rawptr) -> rawptr ---
	@(private = "file", link_name = "CGDataProviderCopyData")
	icon_pixels :: proc(provider: rawptr) -> rawptr ---
}

@(private)
png_square :: proc(bytes: []u8, size: u32) -> bool {
	return png_square_impl(bytes, size, nil, false)
}

@(private = "file")
png_square_impl :: proc(bytes: []u8, size: u32, check: ^Read_Progress_Check, $checked: bool) -> bool {
	if !content_tick(check, checked, 1) do return false
	if len(bytes) < 33 || string(bytes[:8]) != "\x89PNG\r\n\x1a\n" ||
		be32_at(bytes, 8) != 13 || string(bytes[12:16]) != "IHDR" ||
		be32_at(bytes, 16) != size || be32_at(bytes, 20) != size {
		return content_reject(check, checked, .Icon)
	}
	if !content_tick(check, checked, 0) do return false

	// Register each owned resource before its return tick. Releases are
	// unconditional and carry no progress callbacks.
	if !content_tick(check, checked, 1) do return false
	data := icon_data(nil, raw_data(bytes), len(bytes))
	if data == nil do return content_reject(check, checked, .Icon)
	defer icon_release(data)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	source := icon_source(data, nil)
	if source == nil do return content_reject(check, checked, .Icon)
	defer icon_release(source)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	if icon_count(source) != 1 do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false
	if !content_tick(check, checked, 1) do return false
	if icon_status(source, 0) != 0 do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	image := icon_decode(source, 0, nil)
	if image == nil do return content_reject(check, checked, .Icon)
	defer icon_release(image)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	if icon_width(image) != uint(size) do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false
	if !content_tick(check, checked, 1) do return false
	if icon_height(image) != uint(size) do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	provider := icon_provider(image)
	if provider == nil do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	decoded := icon_pixels(provider)
	if decoded == nil do return content_reject(check, checked, .Icon)
	defer icon_release(decoded)
	if !content_tick(check, checked, 0) do return false

	if !content_tick(check, checked, 1) do return false
	if icon_data_size(decoded) <= 0 do return content_reject(check, checked, .Icon)
	return content_tick(check, checked, 0)
}

@(private)
ICON_TAGS :: [?]string{"icp4", "icp5", "icp6", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"}
@(private)
ICON_SIZES :: [?]u32{16, 32, 64, 128, 256, 512, 1024, 32, 64, 256, 512}

@(private)
valid_icon :: proc(bytes: []u8) -> bool {
	return valid_icon_impl(bytes, nil, false)
}

@(private)
valid_icon_impl :: proc(bytes: []u8, check: ^Read_Progress_Check, $checked: bool) -> bool {
	if !content_tick(check, checked, 1) do return false
	if len(bytes) < 8 || len(bytes) > dd.MAX_ICON_BYTES || string(bytes[:4]) != "icns" ||
		be32_at(bytes, 4) != u32(len(bytes)) {return content_reject(check, checked, .Icon)}
	// icp6 is the optional non-Retina 64px representation.
	needed: bit_set[0..<len(ICON_TAGS)] = {0, 1, 3, 4, 5, 6, 7, 8, 9, 10}
	sizes := ICON_SIZES
	seen: bit_set[0..<len(ICON_TAGS)]
	left := bytes[8:]
	if len(left) == 0 do return content_reject(check, checked, .Icon)
	if !content_tick(check, checked, 0) do return false
	for len(left) != 0 {
		if !content_tick(check, checked, 1) do return false
		if len(left) < 8 do return content_reject(check, checked, .Icon)
		index := -1
		for tag, i in ICON_TAGS {
			if tag == string(left[:4]) {
				index = i
				break
			}
		}
		size := int(be32_at(left, 4))
		if index < 0 || index in seen || size < 8 || size > len(left) do return content_reject(check, checked, .Icon)
		if !content_tick(check, checked, 0) do return false
		if !png_square_impl(left[8:size], sizes[index], check, checked) do return false
		seen += {index}
		left = left[size:]
		if len(left) == 0 && seen & needed != needed do return content_reject(check, checked, .Icon)
		if !content_tick(check, checked, 0) do return false
	}
	return true
}
