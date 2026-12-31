#+build darwin
package local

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

// No product loads rely on LC_RPATH, executable-relative or local libraries.
// Reject unknown commands so a future path-bearing command requires review.
@(private)
valid_image :: proc(bytes: []u8) -> bool {
	_, err := packaging.inspect_image(bytes, .Darwin_Arm64)
	if err != .None || le32_at(bytes, 8) != 0 do return false
	commands_end := 32 + int(le32_at(bytes, 20))
	at := 32
	dylinker := false
	for _ in 0 ..< le32_at(bytes, 16) {
		cmd := le32_at(bytes, at)
		size := int(le32_at(bytes, at + 4))
		payload := bytes[at:at+size]
		at += size
		switch cmd {
		case 0x32: // LC_BUILD_VERSION, including patch and complete tool array.
			if le32_at(payload, 12) > 0x000e_0000 || le32_at(payload, 12) >> 16 == 0 ||
				(size - 24) % 8 != 0 || le32_at(payload, 20) != u32((size - 24) / 8) {return false}
		case 0x1d:
			if int(le32_at(payload, 8)) < commands_end do return false
		case 0x0e: // LC_LOAD_DYLINKER
			if dylinker || size < 16 ||
				load_path(payload, 12) != "/usr/lib/dyld" {return false}
			dylinker = true
		case 0x0c, 0x20, 0x80000018, 0x8000001f, 0x80000023:
			path := load_path(payload, 24)
			if !strings.has_prefix(path, "/usr/lib/") && !strings.has_prefix(path, "/System/Library/") do return false
			rest := path[1:]
			if rest == "" || rest[len(rest)-1] == '/' do return false
			for part in strings.split_iterator(&rest, "/") {
				if !valid_leaf(part) do return false
			}
		case 0x02, 0x0b, 0x19, 0x1b, 0x21, 0x22, 0x26, 0x29, 0x2b, 0x2c,
		     0x2e, 0x31, 0x33, 0x34, 0x36, 0x37, 0x80000022, 0x80000028,
		     0x80000033, 0x80000034:
			// Non-path information used by dyld, debuggers or the linker.
		case:
			return false
		}
	}
	return dylinker
}

@(private)
load_path :: proc(command: []u8, minimum: int) -> string {
	if len(command) <= minimum do return ""
	at := int(le32_at(command, 8))
	if at < minimum || at >= len(command) do return ""
	tail := string(command[at:])
	end := strings.index_byte(tail, 0)
	if end <= 0 do return ""
	for c in transmute([]u8)tail[:end] {
		if c < 0x21 || c > 0x7e || c == '\\' do return ""
	}
	for c in transmute([]u8)tail[end:] {
		if c != 0 do return ""
	}
	return tail[:end]
}

@(private)
PLIST_PREFIX :: `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>noko-app</string>
<key>CFBundleIdentifier</key><string>com.tacogips.noko.app</string>
<key>CFBundleName</key><string>Noko</string>
<key>CFBundleDisplayName</key><string>Noko</string>
<key>CFBundleIconFile</key><string>NokoAppIcon</string>
<key>CFBundleShortVersionString</key><string>%s</string>
<key>CFBundleVersion</key><string>%d</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Noko sends Apple events when you authorize a workflow to control another app.</string>
<key>NSContactsUsageDescription</key><string>Noko reads contacts when you authorize a workflow to look up a person.</string>
<key>NSCalendarsUsageDescription</key><string>Noko reads your calendar for calendar actions you authorize.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Noko changes calendar events when you authorize a workflow to manage them.</string>
<key>NSRemindersUsageDescription</key><string>Noko reads your reminders for reminder actions you authorize.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>Noko manages reminders when you authorize a workflow to create or change them.</string>
<key>NSMicrophoneUsageDescription</key><string>Noko uses your microphone for audio capture you start.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Noko transcribes speech when you request a transcription.</string>
</dict></plist>
`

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
	if len(bytes) < 33 || string(bytes[:8]) != "\x89PNG\r\n\x1a\n" ||
		be32_at(bytes, 8) != 13 || string(bytes[12:16]) != "IHDR" ||
		be32_at(bytes, 16) != size || be32_at(bytes, 20) != size {return false}
	data := icon_data(nil, raw_data(bytes), len(bytes))
	if data == nil do return false
	defer icon_release(data)
	source := icon_source(data, nil)
	if source == nil do return false
	defer icon_release(source)
	if icon_count(source) != 1 || icon_status(source, 0) != 0 do return false
	image := icon_decode(source, 0, nil)
	if image == nil do return false
	defer icon_release(image)
	if icon_width(image) != uint(size) || icon_height(image) != uint(size) do return false
	provider := icon_provider(image)
	if provider == nil do return false
	decoded := icon_pixels(provider)
	if decoded == nil do return false
	defer icon_release(decoded)
	return icon_data_size(decoded) > 0
}

@(private)
ICON_TAGS :: [?]string{"icp4", "icp5", "icp6", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"}
@(private)
ICON_SIZES :: [?]u32{16, 32, 64, 128, 256, 512, 1024, 32, 64, 256, 512}

@(private)
valid_icon :: proc(bytes: []u8) -> bool {
	if len(bytes) < 8 || len(bytes) > dd.MAX_ICON_BYTES || string(bytes[:4]) != "icns" ||
		be32_at(bytes, 4) != u32(len(bytes)) {return false}
	sizes := ICON_SIZES
	seen: bit_set[0..<len(ICON_TAGS)]
	left := bytes[8:]
	for len(left) != 0 {
		if len(left) < 8 do return false
		index := -1
		for tag, i in ICON_TAGS {
			if tag == string(left[:4]) {
				index = i
				break
			}
		}
		size := int(be32_at(left, 4))
		if index < 0 || index in seen || size < 8 || size > len(left) do return false
		if !png_square(left[8:size], sizes[index]) do return false
		seen += {index}
		left = left[size:]
	}
	// icp6 is the optional non-Retina 64px representation.
	needed: bit_set[0..<len(ICON_TAGS)] = {0, 1, 3, 4, 5, 6, 7, 8, 9, 10}
	return seen & needed == needed
}
