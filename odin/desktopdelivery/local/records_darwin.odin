#+build darwin
package deliverylocal

import "core:strings"
import dd ".."

@(private)
Record_Writer :: struct {
	buffer: []u8,
	at: int,
	failed: bool,
}

@(private)
put_raw :: proc(w: ^Record_Writer, bytes: []u8) {
	if w.failed || len(bytes) > len(w.buffer) - w.at {
		w.failed = true
		return
	}
	copy(w.buffer[w.at:], bytes)
	w.at += len(bytes)
}

@(private)
put_u32 :: proc(w: ^Record_Writer, value: u32) {
	bytes := u32be(value)
	put_raw(w, (^[4]u8)(&bytes)^[:])
}

@(private)
put_u64 :: proc(w: ^Record_Writer, value: u64) {
	bytes := u64be(value)
	put_raw(w, (^[8]u8)(&bytes)^[:])
}

@(private)
put_text :: proc(w: ^Record_Writer, s: string) {
	if len(s) > dd.MAX_RECORD_BYTES {
		w.failed = true
		return
	}
	put_u32(w, u32(len(s)))
	put_raw(w, transmute([]u8)s)
}

@(private)
Record_Reader :: struct {
	left: []u8,
	failed: bool,
}

@(private)
take :: proc(r: ^Record_Reader, n: int) -> []u8 {
	if r.failed || n < 0 || n > len(r.left) {
		r.failed = true
		return nil
	}
	out := r.left[:n]
	r.left = r.left[n:]
	return out
}

@(private)
get_u32 :: proc(r: ^Record_Reader) -> u32 {
	b := take(r, 4)
	if b == nil do return 0
	return be32_at(b, 0)
}

@(private)
get_u64 :: proc(r: ^Record_Reader) -> u64 {
	b := take(r, 8)
	if b == nil do return 0
	return u64(be32_at(b, 0)) << 32 | u64(be32_at(b, 4))
}

@(private)
get_text :: proc(r: ^Record_Reader, max_size: int) -> string {
	n := int(get_u32(r))
	if n > max_size {
		r.failed = true
		return ""
	}
	b := take(r, n)
	if strings.index_byte(string(b), 0) >= 0 do r.failed = true
	return string(b)
}

@(private)
get_digest :: proc(r: ^Record_Reader) -> (digest: dd.Digest) {
	copy(digest[:], take(r, len(digest)))
	return
}

@(private)
put_member :: proc(w: ^Record_Writer, member: dd.Member) {
	put_text(w, member.name)
	put_u32(w, u32(member.kind))
	put_u32(w, u32(member.role))
	put_u32(w, u32(member.mode))
	put_u64(w, member.length)
	digest := member.digest
	put_raw(w, digest[:])
}

@(private)
get_member :: proc(r: ^Record_Reader) -> dd.Member {
	name := get_text(r, 255)
	kind, role, mode := get_u32(r), get_u32(r), get_u32(r)
	length := get_u64(r)
	digest := get_digest(r)
	if kind > u32(dd.Member_Kind.Icon) || role > u32(dd.Role.Storage) || mode > 0o777 {
		r.failed = true
		return {}
	}
	return {name, dd.Member_Kind(kind), dd.Role(role), u16(mode), length, digest}
}

@(private)
BUILD_FORMAT :: "noko-desktop-build/v1"
@(private)
BUNDLE_FORMAT :: "noko-desktop-bundle/v1"
@(private)
TARGET :: "darwin_arm64"
@(private)
DEPENDENCIES :: [?]string{"emaki", "hako-sqlite", "http-tls", "soko"}
@(private)
MAX_ARGS :: 32

@(private)
write_build_record :: proc(buffer: []u8, generation: dd.ID, b: ^dd.Build) -> []u8 {
	w := Record_Writer{buffer = buffer}
	put_text(&w, BUILD_FORMAT)
	id := generation
	put_raw(&w, id[:])
	put_text(&w, b.version)
	put_u64(&w, b.build_number)
	put_text(&w, b.revision)
	put_raw(&w, b.source[:])
	put_raw(&w, b.compiler[:])
	put_u32(&w, u32(b.mode))
	put_text(&w, b.target)
	put_u32(&w, u32(len(b.dependencies)))
	for dependency in b.dependencies {
		put_text(&w, dependency.name)
		digest := dependency.identity
		put_raw(&w, digest[:])
	}
	for role in dd.Role {
		args := b.arguments[role]
		put_u32(&w, u32(len(args)))
		for arg in args do put_text(&w, arg)
		put_member(&w, b.members[role])
	}
	return nil if w.failed else buffer[:w.at]
}

@(private)
valid_revision :: proc(revision: string) -> bool {
	if len(revision) != 40 || revision == "0000000000000000000000000000000000000000" do return false
	for c in transmute([]u8)revision {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') do return false
	}
	return true
}

@(private)
parse_build_record :: proc(bytes: []u8, pin: dd.Build_Pin) -> (dd.Build, dd.Error) {
	if len(bytes) > dd.MAX_RECORD_BYTES || pin.generation == {} || pin.digest == {} ||
		hash_bytes(bytes) != pin.digest {return {}, .Pin}
	id := pin.generation
	r := Record_Reader{left = bytes}
	if get_text(&r, 32) != BUILD_FORMAT || string(take(&r, len(pin.generation))) != string(id[:]) {
		return {}, .Record
	}
	b: dd.Build
	b.version = get_text(&r, dd.MAX_VERSION_BYTES)
	b.build_number = get_u64(&r)
	b.revision = get_text(&r, 40)
	b.source, b.compiler = get_digest(&r), get_digest(&r)
	mode := get_u32(&r)
	b.target = get_text(&r, 32)
	if version_core(b.version) == "" || b.build_number == 0 || !valid_revision(b.revision) ||
		b.source == {} || b.compiler == {} || (mode != u32(dd.Build_Mode.Check) && mode != u32(dd.Build_Mode.Release)) ||
		b.target != TARGET || get_u32(&r) != u32(len(DEPENDENCIES)) {return {}, .Record}
	b.mode = dd.Build_Mode(mode)
	for expected in DEPENDENCIES {
		if get_text(&r, 32) != expected || get_digest(&r) == {} do return {}, .Record
	}
	leaves := ROLE_LEAF
	for role in dd.Role {
		n := int(get_u32(&r))
		if !read_build_arguments(&r, role, b.mode, b.version, leaves[role], n) do return {}, .Record
		m := get_member(&r)
		if m.name != leaves[role] || m.kind != .Executable || m.role != role || m.mode != 0o755 ||
			m.length == 0 || m.length > dd.MAX_IMAGE_BYTES || m.digest == {} {return {}, .Record}
		b.members[role] = m
	}
	if r.failed || len(r.left) != 0 do return {}, .Record
	// The stage needs member and identity fields only. Re-decoding argv is
	// intentionally avoided on the execution path.
	return b, .None
}

@(private)
BUNDLE_LAYOUT :: [dd.BUNDLE_MEMBER_COUNT]dd.Member{
	{name = "Contents", kind = .Directory, mode = 0o755},
	{name = "Contents/Info.plist", kind = .Plist, mode = 0o644},
	{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
	{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
	{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
	{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
	{name = "Contents/Resources", kind = .Directory, mode = 0o755},
	{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
}

@(private)
layout_match :: proc(layout, m: dd.Member) -> bool {
	if layout.name != m.name || layout.kind != m.kind || layout.role != m.role || layout.mode != m.mode do return false
	switch m.kind {
	case .Invalid: return false
	case .Directory: return m.length == 0 && m.digest == {}
	case .Plist: return m.length > 0 && m.length <= dd.MAX_RECORD_BYTES && m.digest != {}
	case .Icon: return m.length > 0 && m.length <= dd.MAX_ICON_BYTES && m.digest != {}
	case .Executable: return m.length > 0 && m.length <= dd.MAX_IMAGE_BYTES && m.digest != {}
	}
	return false
}

@(private)
tree_digest :: proc(bundle: ^dd.Bundle) -> dd.Digest {
	buffer: [4096]u8
	w := Record_Writer{buffer = buffer[:]}
	put_text(&w, "noko-desktop-tree/v1")
	put_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for member in bundle.members do put_member(&w, member)
	if w.failed do return {}
	return hash_bytes(buffer[:w.at])
}

@(private)
write_bundle_record :: proc(buffer: []u8, generation: dd.ID, bundle: ^dd.Bundle) -> []u8 {
	w := Record_Writer{buffer = buffer}
	put_text(&w, BUNDLE_FORMAT)
	id := generation
	put_raw(&w, id[:])
	put_raw(&w, bundle.build_digest[:])
	put_text(&w, bundle.version)
	put_u64(&w, bundle.build_number)
	put_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for member in bundle.members do put_member(&w, member)
	put_raw(&w, bundle.tree_digest[:])
	return nil if w.failed else buffer[:w.at]
}

@(private)
// Version borrows the receipt bytes. Member names are static.
parse_bundle_record :: proc(bytes: []u8, pin: dd.Bundle_Pin) -> (dd.Bundle, dd.Error) {
	if len(bytes) > dd.MAX_RECORD_BYTES || pin.generation == {} || pin.digest == {} ||
		hash_bytes(bytes) != pin.digest {return {}, .Pin}
	id := pin.generation
	r := Record_Reader{left = bytes}
	if get_text(&r, 32) != BUNDLE_FORMAT || string(take(&r, len(pin.generation))) != string(id[:]) {
		return {}, .Record
	}
	bundle: dd.Bundle
	bundle.build_digest = get_digest(&r)
	bundle.version = get_text(&r, dd.MAX_VERSION_BYTES)
	bundle.build_number = get_u64(&r)
	if bundle.build_digest == {} || version_core(bundle.version) == "" || bundle.build_number == 0 ||
		get_u32(&r) != dd.BUNDLE_MEMBER_COUNT {return {}, .Record}
	for expected, i in BUNDLE_LAYOUT {
		m := get_member(&r)
		if !layout_match(expected, m) do return {}, .Record
		m.name = expected.name
		bundle.members[i] = m
	}
	bundle.tree_digest = get_digest(&r)
	if r.failed || len(r.left) != 0 || bundle.tree_digest == {} ||
		tree_digest(&bundle) != bundle.tree_digest {return {}, .Record}
	return bundle, .None
}

@(private)
valid_absolute :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) >= PATH_CAP || s[0] != '/' || s[len(s)-1] == '/' do return false
	rest := s[1:]
	for part in strings.split_iterator(&rest, "/") {
		if !valid_leaf(part) do return false
	}
	return true
}

@(private)
read_build_arguments :: proc(r: ^Record_Reader, role: dd.Role, mode: dd.Build_Mode, version, leaf: string, argc: int) -> bool {
	entries, vet := ROLE_SOURCE, ROLE_VET
	fixed := [?]string{
		"build", entries[role], "-target:darwin_arm64", "-minimum-os-version:14.0", "-thread-count:1",
		"-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
		"-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", vet[role],
		"-o:speed" if mode == .Release else "-o:none",
	}
	if argc != len(fixed)+2+(1 if role == .CLI else 0) do return false
	exe := get_text(r, PATH_CAP)
	if !valid_absolute(exe) || !strings.has_suffix(exe, "/odin") do return false
	for field in fixed {
		if get_text(r, PATH_CAP) != field do return false
	}
	out := get_text(r, PATH_CAP+5)
	if !strings.has_prefix(out, "-out:") || !valid_absolute(out[5:]) do return false
	if out[strings.last_index_byte(out, '/')+1:] != leaf do return false
	if role == .CLI {
		arg := get_text(r, dd.MAX_VERSION_BYTES+24)
		prefix :: "-define:NOKO_VERSION="
		if !strings.has_prefix(arg, prefix) || arg[len(prefix):] != version do return false
	}
	return !r.failed
}
