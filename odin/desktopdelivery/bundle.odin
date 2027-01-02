#+vet explicit-allocators
package desktopdelivery

import "core:compress"
import "core:compress/deflate"
import "core:crypto/sha2"
import "core:hash"
import "base:intrinsics"
import "core:mem"
import "core:strconv"
import "core:strings"
import "../packaging"

@(private)
BUILD_FORMAT :: "noko.desktop.build.v1"
@(private)
BUNDLE_FORMAT :: "noko.desktop.bundle.v1"
@(private)
TREE_FORMAT :: "noko.desktop.tree.v1"
@(private)
MAX_BUILD_ITEMS :: 256

TARGET :: "darwin-arm64"
ROLE_LEAVES :: [Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}

@(private)
LAYOUT :: [BUNDLE_MEMBER_COUNT]Member{
	{name = "Contents", kind = .Directory, mode = 0o755},
	{name = "Contents/Info.plist", kind = .Plist, mode = 0o644},
	{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
	{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
	{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
	{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
	{name = "Contents/Resources", kind = .Directory, mode = 0o755},
	{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
}

digest_bytes :: proc(data: []u8) -> (digest: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return
}

// Returns the borrowed numeric core after validating the complete desktop version.
short_version :: proc(version: string) -> (string, Error) {
	if len(version) == 0 || len(version) > MAX_VERSION_BYTES do return "", .Version
	prerelease, has_build, build := strings.partition(version, "+")
	core, has_tail, tail := strings.partition(prerelease, "-")
	if !packaging.valid_version(core) ||
	   (has_tail != "" && !version_identifiers(tail, true)) ||
	   (has_build != "" && !version_identifiers(build, false)) {
		return "", .Version
	}
	return core, .None
}

@(private)
version_identifiers :: proc(value: string, no_numeric_padding: bool) -> bool {
	rest := value
	for {
		part, more, next := strings.partition(rest, ".")
		if len(part) == 0 do return false
		numeric := true
		for c in transmute([]u8)part {
			digit := c >= '0' && c <= '9'
			if !digit && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && c != '-' {
				return false
			}
			numeric = numeric && digit
		}
		if no_numeric_padding && numeric && len(part) > 1 && part[0] == '0' do return false
		if more == "" do return true
		rest = next
	}
}

// Parses canonical positive unsigned decimal, checking before multiplying.
parse_build_number :: proc(text: string) -> (u64, Error) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' do return 0, .Version
	number: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' do return 0, .Version
		digit := u64(c - '0')
		if number > (max(u64) - digit) / 10 do return 0, .Bounds
		number = number * 10 + digit
	}
	return number, .None
}

@(private)
Writer :: struct {
	bytes: []u8,
	size: int,
	bad: bool,
	hashing: bool,
	ctx: sha2.Context_256,
}

@(private)
write_bytes :: proc(w: ^Writer, bytes: []u8) {
	if w.bad do return
	if len(bytes) > MAX_RECORD_BYTES - w.size ||
	   (w.bytes != nil && len(bytes) > len(w.bytes) - w.size) {
		w.bad = true
		return
	}
	if w.bytes != nil do copy(w.bytes[w.size:], bytes)
	if w.hashing do sha2.update(&w.ctx, bytes)
	w.size += len(bytes)
}

@(private)
write_uint :: proc(w: ^Writer, value: $T) where intrinsics.type_is_unsigned(T) {
	bytes: [size_of(T)]u8
	for i in 0 ..< len(bytes) {
		bytes[i] = u8((value >> uint(8 * (len(bytes) - 1 - i))) & 0xff)
	}
	write_bytes(w, bytes[:])
}

@(private)
write_text :: proc(w: ^Writer, value: string) {
	if len(value) > MAX_RECORD_BYTES {
		w.bad = true
		return
	}
	write_uint(w, u32(len(value)))
	write_bytes(w, transmute([]u8)value)
}

@(private)
start_hash :: proc(w: ^Writer) {
	w.hashing = true
	sha2.init_256(&w.ctx)
}

@(private)
finish_hash :: proc(w: ^Writer) -> (Digest, Error) {
	if w.bad do return {}, .Bounds
	d: Digest
	sha2.final(&w.ctx, d[:])
	return d, .None
}

@(private)
Reader :: struct { rest: []u8, bad: bool }

@(private)
read_bytes :: proc(r: ^Reader, size: int) -> []u8 {
	if r.bad || size < 0 || size > len(r.rest) {
		r.bad = true
		return nil
	}
	bytes := r.rest[:size]
	r.rest = r.rest[size:]
	return bytes
}

@(private)
read_uint :: proc(r: ^Reader, $T: typeid) -> T where intrinsics.type_is_unsigned(T) {
	value: T
	for byte in read_bytes(r, size_of(T)) {
		value = (value << 8) | T(byte)
	}
	return value
}

@(private)
read_text :: proc(r: ^Reader) -> string {
	size := read_uint(r, u32)
	if size > MAX_RECORD_BYTES {
		r.bad = true
		return ""
	}
	return string(read_bytes(r, int(size)))
}

@(private)
read_digest :: proc(r: ^Reader) -> (value: Digest) {
	copy(value[:], read_bytes(r, len(value)))
	return
}

@(private)
write_member :: proc(w: ^Writer, m: Member) {
	write_text(w, m.name)
	write_uint(w, u8(m.kind))
	write_uint(w, u8(m.role))
	write_uint(w, m.mode)
	write_uint(w, m.length)
	digest := m.digest
	write_bytes(w, digest[:])
}

@(private)
read_member :: proc(r: ^Reader) -> Member {
	return {
		name = read_text(r), kind = Member_Kind(read_uint(r, u8)),
		role = Role(read_uint(r, u8)), mode = read_uint(r, u16),
		length = read_uint(r, u64), digest = read_digest(r),
	}
}

@(private)
valid_build :: proc(b: ^Build) -> bool {
	if b == nil do return false
	_, version_error := short_version(b.version)
	if version_error != .None || b.build_number == 0 || b.target != TARGET ||
	   b.source == {} || b.compiler == {} || (b.mode != .Check && b.mode != .Release) ||
	   (len(b.revision) != 40 && len(b.revision) != 64) ||
	   len(b.dependencies) == 0 || len(b.dependencies) > MAX_BUILD_ITEMS {
		return false
	}
	for c in transmute([]u8)b.revision {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') do return false
	}
	prior := ""
	for d in b.dependencies {
		if len(d.name) > 128 || strings.compare(prior, d.name) >= 0 || d.identity == {} do return false
		for c in transmute([]u8)d.name {
			if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') &&
			   c != '-' && c != '_' && c != '.' {
				return false
			}
		}
		prior = d.name
	}
	leaves := ROLE_LEAVES
	for role in Role {
		m := b.members[role]
		if m.name != leaves[role] || m.kind != .Executable || m.role != role ||
		   m.mode != 0o755 || m.length == 0 || m.length > MAX_IMAGE_BYTES || m.digest == {} ||
		   len(b.arguments[role]) == 0 || len(b.arguments[role]) > MAX_BUILD_ITEMS {
			return false
		}
		for arg in b.arguments[role] {
			if len(arg) > MAX_RECORD_BYTES || strings.index_byte(arg, 0) >= 0 do return false
		}
	}
	return true
}

@(private)
write_build :: proc(w: ^Writer, b: ^Build) {
	write_text(w, BUILD_FORMAT)
	write_text(w, b.version)
	write_uint(w, b.build_number)
	write_text(w, b.revision)
	write_bytes(w, b.source[:])
	write_bytes(w, b.compiler[:])
	write_uint(w, u8(b.mode))
	write_text(w, b.target)
	write_uint(w, u32(len(b.dependencies)))
	for &d in b.dependencies {
		write_text(w, d.name)
		write_bytes(w, d.identity[:])
	}
	for role in Role {
		write_uint(w, u32(len(b.arguments[role])))
		for arg in b.arguments[role] do write_text(w, arg)
		write_member(w, b.members[role])
	}
}

build_digest :: proc(b: ^Build) -> (Digest, Error) {
	if !valid_build(b) do return {}, .Record
	w: Writer
	start_hash(&w)
	write_build(&w, b)
	return finish_hash(&w)
}

@(private)
allocate_record :: proc(w: Writer, allocator: mem.Allocator) -> ([]u8, Error) {
	if w.bad do return nil, .Bounds
	result, err := make([]u8, w.size, allocator)
	if err != nil do return nil, .Allocation
	return result, .None
}

// Returns an exact allocation from allocator. The caller owns it.
encode_build :: proc(b: ^Build, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	if !valid_build(b) do return nil, .Record
	w: Writer
	write_build(&w, b)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_build(&w, b)
	return bytes, .None
}

// The caller supplies the expected digest independently of record. Strings
// borrow record; dependency and argument arrays live in the supplied arena.
decode_build :: proc(record: []u8, expected: Digest, allocator: mem.Allocator) -> (Build, Error) {
	if len(record) > MAX_RECORD_BYTES do return {}, .Bounds
	if expected == {} || digest_bytes(record) != expected do return {}, .Pin
	r := Reader{rest = record}
	if read_text(&r) != BUILD_FORMAT do return {}, .Record
	b := Build{
		version = read_text(&r), build_number = read_uint(&r, u64),
		revision = read_text(&r), source = read_digest(&r), compiler = read_digest(&r),
		mode = Build_Mode(read_uint(&r, u8)), target = read_text(&r),
	}
	published := false
	defer if !published {
		delete(b.dependencies, allocator)
		for role in Role do delete(b.arguments[role], allocator)
	}
	count := read_uint(&r, u32)
	if r.bad || count < 1 || count > MAX_BUILD_ITEMS ||
	   count > u32(len(r.rest) / (4 + size_of(Digest))) {
		return {}, .Record
	}
	deps, alloc_err := make([]Dependency, int(count), allocator)
	if alloc_err != nil do return {}, .Allocation
	b.dependencies = deps
	for &d in deps {
		d = {read_text(&r), read_digest(&r)}
	}
	for role in Role {
		argc := read_uint(&r, u32)
		if r.bad || argc < 1 || argc > MAX_BUILD_ITEMS || argc > u32(len(r.rest) / 4) do return {}, .Record
		args, args_err := make([]string, int(argc), allocator)
		if args_err != nil do return {}, .Allocation
		b.arguments[role] = args
		for &arg in args do arg = read_text(&r)
		b.members[role] = read_member(&r)
	}
	if r.bad || len(r.rest) != 0 || !valid_build(&b) do return {}, .Record
	published = true
	return b, .None
}

@(private)
PLIST_HEAD :: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" +
              "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" +
              "<plist version=\"1.0\">\n<dict>\n"

@(private)
PLIST_FIXED :: [][2]string{
	{"CFBundlePackageType", "APPL"},
	{"CFBundleExecutable", "noko-app"},
	{"CFBundleIdentifier", BUNDLE_ID},
	{"CFBundleName", "Noko"},
	{"CFBundleDisplayName", "Noko"},
	{"CFBundleIconFile", "NokoAppIcon"},
	{"LSMinimumSystemVersion", MINIMUM_OS},
	{"NSAppleEventsUsageDescription", "Noko sends Apple events for automation you approve."},
	{"NSContactsUsageDescription", "Noko reads contact details for contact actions you request."},
	{"NSCalendarsUsageDescription", "Noko reads calendar events for calendar actions you request."},
	{"NSCalendarsFullAccessUsageDescription", "Noko reads and updates calendars when you approve a calendar action."},
	{"NSRemindersUsageDescription", "Noko reads reminders for reminder actions you request."},
	{"NSRemindersFullAccessUsageDescription", "Noko reads and updates reminders when you approve a reminder action."},
	{"NSMicrophoneUsageDescription", "Noko uses the microphone when you choose voice input."},
	{"NSSpeechRecognitionUsageDescription", "Noko transcribes speech when you choose voice input."},
}

@(private)
literal :: proc(w: ^Writer, value: string) {
	write_bytes(w, transmute([]u8)value)
}

@(private)
xml_text :: proc(w: ^Writer, value: string) {
	bytes := transmute([]u8)value
	first := 0
	for c, i in bytes {
		replacement: string
		switch c {
		case '&': replacement = "&amp;"
		case '<': replacement = "&lt;"
		case '>': replacement = "&gt;"
		case '"': replacement = "&quot;"
		case '\'': replacement = "&apos;"
		}
		if replacement != "" {
			write_bytes(w, bytes[first:i])
			literal(w, replacement)
			first = i + 1
		}
	}
	write_bytes(w, bytes[first:])
}

@(private)
plist_string :: proc(w: ^Writer, key, value: string) {
	literal(w, "\t<key>")
	xml_text(w, key)
	literal(w, "</key><string>")
	xml_text(w, value)
	literal(w, "</string>\n")
}

@(private)
write_plist :: proc(w: ^Writer, short: string, number: u64) {
	literal(w, PLIST_HEAD)
	for pair in PLIST_FIXED do plist_string(w, pair[0], pair[1])
	decimal: [20]u8
	plist_string(w, "CFBundleShortVersionString", short)
	decimal_text, _ := strconv.write_uint(decimal[:], number, 10)
	plist_string(w, "CFBundleVersion", decimal_text)
	literal(w, "\t<key>LSUIElement</key><true/>\n\t<key>NSHighResolutionCapable</key><true/>\n</dict>\n</plist>\n")
}

// Returns the exact deterministic Info.plist bytes in allocator.
render_plist :: proc(version: string, number: u64, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	short := short_version(version) or_return
	if number == 0 do return nil, .Version
	w: Writer
	write_plist(&w, short, number)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_plist(&w, short, number)
	return bytes, .None
}

@(private)
tree_digest :: proc(members: ^[BUNDLE_MEMBER_COUNT]Member) -> (Digest, Error) {
	w: Writer
	start_hash(&w)
	write_text(&w, TREE_FORMAT)
	write_uint(&w, u32(len(members)))
	for m in members do write_member(&w, m)
	return finish_hash(&w)
}

// Result strings live in allocator or static layout storage. No output borrows
// the build record or icon bytes. The adapter uses render_plist for staging.
describe :: proc(b: ^Build, metadata: Metadata, allocator: mem.Allocator) -> (result: Bundle, error: Error) {
	build := build_digest(b) or_return
	short := short_version(b.version) or_return
	icon_error := validate_icon(metadata, allocator)
	if icon_error != .None do return {}, icon_error
	w: Writer
	start_hash(&w)
	write_plist(&w, short, b.build_number)
	plist := finish_hash(&w) or_return
	bundle := Bundle{build_digest = build, build_number = b.build_number, members = LAYOUT}
	for &m in bundle.members {
		switch m.kind {
		case .Executable: m.length, m.digest = b.members[m.role].length, b.members[m.role].digest
		case .Plist: m.length, m.digest = u64(w.size), plist
		case .Icon: m.length, m.digest = u64(len(metadata.icon)), metadata.icon_digest
		case .Directory, .Invalid:
		}
	}
	bundle.tree_digest = tree_digest(&bundle.members) or_return
	version, alloc_err := strings.clone(b.version, allocator)
	if alloc_err != nil do return {}, .Allocation
	bundle.version = version
	return bundle, .None
}

@(private)
valid_bundle :: proc(b: ^Bundle) -> bool {
	if b == nil || b.build_digest == {} || b.build_number == 0 do return false
	short, err := short_version(b.version)
	if err != .None do return false
	for expected, i in LAYOUT {
		m := b.members[i]
		if m.name != expected.name || m.kind != expected.kind ||
		   m.role != expected.role || m.mode != expected.mode {
			return false
		}
		switch m.kind {
		case .Directory:
			if m.length != 0 || m.digest != {} do return false
		case .Executable:
			if m.length == 0 || m.length > MAX_IMAGE_BYTES || m.digest == {} do return false
		case .Plist:
			w: Writer
			start_hash(&w)
			write_plist(&w, short, b.build_number)
			digest, hash_error := finish_hash(&w)
			if hash_error != .None || m.length != u64(w.size) || m.digest != digest do return false
		case .Icon:
			if m.length == 0 || m.length > MAX_ICON_BYTES || m.digest == {} do return false
		case .Invalid: return false
		}
	}
	digest, tree_error := tree_digest(&b.members)
	return tree_error == .None && digest == b.tree_digest
}

@(private)
write_bundle :: proc(w: ^Writer, b: ^Bundle) {
	write_text(w, BUNDLE_FORMAT)
	write_bytes(w, b.build_digest[:])
	write_text(w, b.version)
	write_uint(w, b.build_number)
	write_uint(w, u32(len(b.members)))
	for m in b.members do write_member(w, m)
	write_bytes(w, b.tree_digest[:])
}

bundle_digest :: proc(b: ^Bundle) -> (Digest, Error) {
	if !valid_bundle(b) do return {}, .Record
	w: Writer
	start_hash(&w)
	write_bundle(&w, b)
	return finish_hash(&w)
}

// Returns an exact allocation from allocator. The caller owns it.
encode_bundle :: proc(b: ^Bundle, allocator: mem.Allocator) -> (result: []u8, error: Error) {
	if !valid_bundle(b) do return nil, .Record
	w: Writer
	write_bundle(&w, b)
	bytes := allocate_record(w, allocator) or_return
	w = {bytes = bytes}
	write_bundle(&w, b)
	return bytes, .None
}

// Returned strings borrow the authenticated record for its lifetime.
decode_bundle :: proc(record: []u8, expected: Digest) -> (result: Bundle, error: Error) {
	if len(record) > MAX_RECORD_BYTES do return {}, .Bounds
	if expected == {} || digest_bytes(record) != expected do return {}, .Pin
	r := Reader{rest = record}
	if read_text(&r) != BUNDLE_FORMAT do return {}, .Record
	b := Bundle{
		build_digest = read_digest(&r), version = read_text(&r),
		build_number = read_uint(&r, u64),
	}
	if read_uint(&r, u32) != BUNDLE_MEMBER_COUNT do return {}, .Record
	for &m in b.members do m = read_member(&r)
	b.tree_digest = read_digest(&r)
	if r.bad || len(r.rest) != 0 || !valid_bundle(&b) do return {}, .Record
	return b, .None
}

// Observations may be in any order. The adapter supplies all entries from a
// pinned, checked root including empty directories, with digests of read bytes.
match :: proc(b: ^Bundle, observed: []Observed) -> Decision {
	if !valid_bundle(b) do return .Malformed
	if len(observed) != BUNDLE_MEMBER_COUNT do return .Mismatch
	seen: [BUNDLE_MEMBER_COUNT]bool
	for entry in observed {
		found := false
		for expected, i in b.members {
			if expected.name != entry.name do continue
			if seen[i] || expected != entry do return .Mismatch
			seen[i] = true
			found = true
			break
		}
		if !found do return .Mismatch
	}
	return .Allow
}

@(private)
Icon_Size :: struct { tag: string, pixels: int }

@(private)
ICON_SIZES :: [11]Icon_Size{
	{"icp4", 16}, {"icp5", 32}, {"icp6", 64}, {"ic07", 128},
	{"ic08", 256}, {"ic09", 512}, {"ic10", 1024},
	{"ic11", 32}, {"ic12", 64}, {"ic13", 256}, {"ic14", 512},
}

// The reviewed input format is modern ICNS containing square, non-interlaced
// RGB/RGBA PNG representations. Require 512pt at 1x and 2x. Legacy codecs and
// auxiliary containers are not accepted as substitutes for decoded image data.
validate_icon :: proc(metadata: Metadata, scratch: mem.Allocator) -> Error {
	icon := metadata.icon
	if len(icon) > MAX_ICON_BYTES do return .Bounds
	if len(icon) < 8 || metadata.icon_digest == {} ||
	   metadata.icon_digest != digest_bytes(icon) || string(icon[:4]) != "icns" {
		return .Icon
	}
	r := Reader{rest = icon[4:]}
	if read_uint(&r, u32) != u32(len(icon)) do return .Icon
	seen: [len(ICON_SIZES)]bool
	for len(r.rest) > 0 {
		tag := string(read_bytes(&r, 4))
		size := read_uint(&r, u32)
		if r.bad || size < 8 || size - 8 > u32(len(r.rest)) do return .Icon
		data := read_bytes(&r, int(size - 8))
		found := false
		for shape, i in ICON_SIZES {
			if shape.tag != tag do continue
			if seen[i] do return .Icon
			err := validate_icon_png(data, shape.pixels, scratch)
			if err != .None do return err
			seen[i], found = true, true
			break
		}
		if !found do return .Icon
	}
	if !seen[5] || !seen[6] do return .Icon
	return .None
}

@(private)
PNG_Metadata :: enum { Color_Space, Gamma, Chromaticity, Density }

@(private)
validate_icon_png :: proc(data: []u8, pixels: int, allocator: mem.Allocator) -> Error {
	signature := [8]u8{137, 80, 78, 71, 13, 10, 26, 10}
	if len(data) < 8 || mem.compare(data[:8], signature[:]) != 0 do return .Icon
	// Parse first without allocating. Bounds and shape are checked before exposing
	// any input to the decompressor. Revisit only the validated IDAT range.
	r := Reader{rest = data[8:]}
	idat_offset, idat_end, idat_size, channels := 0, 0, 0, 0
	metadata_seen: bit_set[PNG_Metadata]
	for len(r.rest) > 0 {
		offset := len(data) - len(r.rest)
		size := read_uint(&r, u32)
		if r.bad || len(r.rest) < 8 || size > u32(len(r.rest) - 8) do return .Icon
		chunk := read_bytes(&r, 4 + int(size))
		if hash.crc32(chunk) != read_uint(&r, u32) do return .Icon
		payload := chunk[4:]
		switch string(chunk[:4]) {
		case "IHDR":
			if offset != 8 || size != 13 do return .Icon
			header := Reader{rest = payload}
			if read_uint(&header, u32) != u32(pixels) || read_uint(&header, u32) != u32(pixels) ||
			   payload[8] != 8 || (payload[9] != 2 && payload[9] != 6) ||
			   payload[10] != 0 || payload[11] != 0 || payload[12] != 0 {
				return .Icon
			}
			channels = 3
			if payload[9] == 6 do channels = 4
		case "IDAT":
			if channels == 0 || (idat_end != 0 && offset != idat_end) ||
			   len(payload) > len(data) - idat_size {
				return .Icon
			}
			if idat_offset == 0 do idat_offset = offset
			idat_end = len(data) - len(r.rest)
			idat_size += len(payload)
		case "IEND":
			if idat_size == 0 || size != 0 || len(r.rest) != 0 do return .Icon
			return validate_icon_pixels(data[idat_offset:idat_end], idat_size, pixels, channels, allocator)
		case:
			// Permit inert color/physical metadata in normal PNG exports,
			// never alternate pixel formats, animation or compressed profiles.
			if channels == 0 || idat_offset != 0 do return .Icon
			field: PNG_Metadata
			switch string(chunk[:4]) {
			case "sRGB":
				field = .Color_Space
				if size != 1 || payload[0] > 3 do return .Icon
			case "gAMA":
				field = .Gamma
				if size != 4 do return .Icon
			case "cHRM":
				field = .Chromaticity
				if size != 32 do return .Icon
			case "pHYs":
				field = .Density
				if size != 9 || payload[8] > 1 do return .Icon
			case: return .Icon
			}
			if field in metadata_seen do return .Icon
			metadata_seen += {field}
		}
	}
	return .Icon
}

@(private)
validate_icon_pixels :: proc(chunks: []u8, compressed_size, pixels, channels: int, allocator: mem.Allocator) -> Error {
	compressed, alloc_err := make([]u8, compressed_size, allocator)
	if alloc_err != nil do return .Allocation
	defer delete(compressed, allocator)
	r := Reader{rest = chunks}
	offset := 0
	for len(r.rest) > 0 {
		size := int(read_uint(&r, u32)) // Already bounded by validate_icon_png.
		read_bytes(&r, 4)
		copy(compressed[offset:], read_bytes(&r, size))
		read_bytes(&r, 4)
		offset += size
	}
	// Icon sizes are 16 through 1024 and channels 3 or 4. Multiplication
	// is bounded by the largest supported scanline and representation.
	if pixels < 16 || pixels > 1024 || (channels != 3 && channels != 4) do return .Icon
	row := 1 + pixels * channels
	expected := pixels * row
	raw, raw_err := make([dynamic]u8, 0, expected, allocator)
	if raw_err != nil do return .Allocation
	defer delete(raw)
	input := compressed
	stream := compress.init_context_from_slice(&input, output = &raw)
	decoded := deflate.decompress_zlib_from_context(&stream, expected, allocator = allocator)
	if decoded == mem.Allocator_Error.Out_Of_Memory do return .Allocation
	if decoded != nil || len(stream.window) != 0 || len(raw) != expected do return .Icon
	for i in 0 ..< pixels {
		if raw[i * row] > 4 do return .Icon
	}
	return .None
}

@(private)
little_u32 :: proc(data: []u8, offset: int) -> u32 {
	part := data[offset:][:4] // The packaging parser and command checks bound the field.
	return u32(part[0]) | u32(part[1]) << 8 | u32(part[2]) << 16 | u32(part[3]) << 24
}

@(private)
system_path :: proc(name: string) -> bool {
	if !strings.has_prefix(name, "/usr/lib/") && !strings.has_prefix(name, "/System/Library/") {
		return false
	}
	rest := name[1:]
	for {
		part, more, next := strings.partition(rest, "/")
		if part == "" || part == "." || part == ".." do return false
		for c in transmute([]u8)part {
			if c < 0x21 || c > 0x7e || c == '\\' do return false
		}
		if more == "" do return true
		rest = next
	}
}

// Additional desktop restrictions over the existing CLI archive Mach-O check.
// Structural signature validation conveys no signing identity or entitlement.
inspect_executable :: proc(image: []u8) -> Error {
	if len(image) > MAX_IMAGE_BYTES do return .Bounds
	_, err := packaging.inspect_image(image, .Darwin_Arm64)
	if err != .None || little_u32(image, 8) != 0 do return .Image
	end := 32 + int(little_u32(image, 20)) // Bounded by the base parser.
	rest := image[32:end]
	for len(rest) > 0 {
		command, size := little_u32(rest, 0), int(little_u32(rest, 4))
		body := rest[:size]
		rest = rest[size:]
		switch command {
		case 0x32: // LC_BUILD_VERSION
			tools := little_u32(body, 20)
			if little_u32(body, 12) != 0x000e0000 || (size - 24) % 8 != 0 ||
			   tools != u32((size - 24) / 8) { return .Image }
		case 0x1d: // LC_CODE_SIGNATURE
			if little_u32(body, 8) < u32(end) do return .Image
		case 0xc, 0x20, 0x80000018, 0x8000001f, 0x80000023, 0x8000001c, 0xe:
			// Load dylibs, runtime search path or dynamic linker.
			if size < 12 do return .Image
			offset := little_u32(body, 8)
			if offset < 12 || offset >= u32(size) do return .Image
			path := string(body[int(offset):])
			zero := strings.index_byte(path, 0)
			if zero < 0 do return .Image
			if command == 0xe {
				if path[:zero] != "/usr/lib/dyld" do return .Image
			} else if !system_path(path[:zero]) {
				return .Image
			}
		case 0x6, 0x7, 0x9, 0xd, 0xf, 0x10, 0x24, 0x25, 0x27, 0x2f, 0x30:
			// Obsolete loader paths, dylib/dylinker identity and dyld environment.
			return .Image
		}
	}
	return .None
}

// The already resolved bundle root must leave room for the longest adjacent
// executable path and its terminator in the product's Darwin path buffers.
fits_bundle_path :: proc(resolved_root: string) -> bool {
	longest_suffix :: "/Contents/MacOS/noko-storage"
	buffer_bytes :: 1024
	return len(resolved_root) > 1 && len(resolved_root) < buffer_bytes - len(longest_suffix) &&
	       resolved_root[0] == '/' && resolved_root[len(resolved_root) - 1] != '/' &&
	       strings.index_byte(resolved_root, 0) < 0
}

// Call after decode_build with the external build pin and before launching
// any image, even a help probe. Inspections of copied bytes use the same rule.
verify_build_image :: proc(b: ^Build, role: Role, image: []u8) -> Error {
	if !valid_build(b) || int(role) < int(Role.App) || int(role) > int(Role.Storage) do return .Record
	if len(image) > MAX_IMAGE_BYTES do return .Bounds
	expected := b.members[role]
	if u64(len(image)) != expected.length || digest_bytes(image) != expected.digest do return .Pin
	return inspect_executable(image)
}
